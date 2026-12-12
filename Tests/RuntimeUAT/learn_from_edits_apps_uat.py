#!/usr/bin/env python3
"""Learn-from-edits across REAL destination apps (#996): does the feature see
a fix made in each app the way a person makes it, with the keyboard?

    python3 Tests/RuntimeUAT/learn_from_edits_apps_uat.py --run-dir <dir> --export <fp32 dir> \\
        [--apps slack,discord,whatsapp,gmail,word,excel,notes,mail,safari,vscode,ghostty,obsidian,textedit]

Per app: open a fresh text field, dictate the carrier sentence (ends in "sorab") through
BlackHole, wait for the paste, then fix the LAST word with the keyboard the
way a person does (backspace over it, type "Saurabh"), and read what the
feature did from `app.log`: was the paste watched (`learn_skipped` names why
not), did the watch see the edit (`learn_observation_ended` names how it
ended), did the judge run, did the save land (`learn_added`, then the alias
in `custom-words.json`), and was the Undo pill offered (`learn_undo_shown`,
recorded, never pressed). One row per app with the deciding token. The fix is typed, never set through
accessibility, because the question is whether the feature can SEE a fix in
that app, and setting the value would answer a different question.

Safety: no Enter/Return is ever pressed in any app; every app is asserted
frontmost before each keystroke; each field is cleared afterwards
(select-all, delete) and Mail's draft is discarded. Chat apps get text in
their compose box only. Before clearing the word list, the drill saves a
private backup. After an interrupted run, quit EnviousWispr and use
`--restore-words` before reopening it. Recover words only; this command
does not restore audio or preferences. If you have edited the list since
the interruption, copy the current list aside first.
Full-screen screenshots are optional evidence; enable with `--screenshots`.

Exit 0 when every app has a verdict, 2 when an app could not be staged
(INSTRUMENT), 3 when the restore is unverified.
"""

import argparse
import base64
import contextlib
import fcntl
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import app_log  # noqa: E402
import take_gate as tg  # noqa: E402
import learn_from_edits_uat as d  # noqa: E402
import simulate_input as si  # noqa: E402
import wispr_eyes as w  # noqa: E402
from ui_helpers import activate_app, element_frame, find_app_pid, find_element, get_attr, get_ax_app, perform_action, set_attr  # noqa: E402
from learn_from_edits_uat import find_button_by_prefix  # noqa: E402

# The carrier is a plain English sentence with the mishearing in it. Its
# language read no longer gates anything (every language is eligible, founder
# 2026-09-21; the `language_unsupported` skip of the 2026-09-20 baseline is
# gone), so the sentence is kept for continuity with the baseline scorecard.
SENTENCE = "Please send the invoices for this month to sorab"
# --paragraph: the same mishearing in the MIDDLE of a three-sentence paragraph
# (founder, 2026-09-20: "let's try longer sentences, like full paragraphs").
# The fix then needs the caret moved back into the text, which a person does
# with a click; the drill places the caret through the field's own selected
# range (settable in every host measured today) and types from there. The
# read-back must show the fix at the anchor or the row is INSTRUMENT.
PARAGRAPH = (
    "I went through the numbers with the team this morning and we are in good shape for the quarter. "
    "Please send the invoices for this month to sorab. "
    "He will forward them to finance before the end of the week so nothing slips."
)
PARAGRAPH_BEFORE, PARAGRAPH_AFTER = "month to", "He will"
EXPECT = "invoices"
# #3368 `--send-after`: what Codex receives when the drill sends; harmless if a model acts on it.
SEND_SENTENCE = "Reply with only the word okay and do nothing else"
# `--then send`: the fix is typed, then Return. The mishearing stays the LAST word.
SEND_FIX_SENTENCE = "Reply with only the word okay and do nothing else. Signed sorab"
CODEX_TEST_CHAT = None
CODEX_THREAD = None  # `--codex-thread`: the existing test chat every round types into  # title of the chat this run's Codex rounds share (founder 2026-10-20)
CORRECT = "Saurabh"
LOCAL_PAGE = "/tmp/ew-lfe-matrix.html"
GMAIL_COMPOSE = "https://mail.google.com/mail/?view=cm&fs=1&tf=1"  # a full-screen compose with an empty body

APPS = {
    # name: (bundle id, app name for AppleScript / activation, kind)
    "textedit": ("com.apple.TextEdit", "TextEdit", "native"),
    "notes": ("com.apple.Notes", "Notes", "native"),
    "mail": ("com.apple.mail", "Mail", "native"),
    "safari": ("com.apple.Safari", "Safari", "browser"),
    "gmail": ("com.google.Chrome", "Google Chrome", "browser"),
    # #3101: Chrome on a LOCAL page (never the founder's work Gmail); same textarea as the Safari page.
    "chrome": ("com.google.Chrome", "Google Chrome", "browser"),  # Gmail compose in Chrome (founder: "for chrome test in gmail")
    "word": ("com.microsoft.Word", "Microsoft Word", "native"),
    "excel": ("com.microsoft.Excel", "Microsoft Excel", "native"),
    "slack": ("com.tinyspeck.slackmacgap", "Slack", "electron"),
    "vscode": ("com.microsoft.VSCode", "Visual Studio Code", "electron"),
    "ghostty": ("com.mitchellh.ghostty", "Ghostty", "terminal"),
    "discord": ("com.hnc.Discord", "Discord", "electron"),
    "obsidian": ("md.obsidian", "Obsidian", "electron"),
    "whatsapp": ("net.whatsapp.WhatsApp", "WhatsApp", "electron"),
    # #3368: the Codex desktop app ships as ChatGPT.app with this bundle id.
    "codex": ("com.openai.codex", "ChatGPT", "native"),
}

# #3948 items 2 and 3 (#3435 Slice A): one row per APPS key (the self-test
# fails until a new host is classified). Trailing class: what a U+00A0 at the
# end of the host's read-back is. `placeholder`: Gmail's caret placeholder, not
# a character a person deletes (excluded from the count). `deletable`: Mail
# turns the pasted trailing space into a real U+00A0 (one Backspace, measured
# 2026-10-19 and 2026-12-11). `unmeasured`: nobody has measured it, so a read-back
# ending in U+00A0 is INSTRUMENT, never a guess. Gate: `strict` reads the staged
# field through `field_text` and checks identity, suffix and caret before any
# key (§3.1 edit gate, Mail default `--then stay` only); `legacy` is the
# drill's original path, unchanged.
HOST_POLICY = {
    "textedit": ("unmeasured", "legacy"),
    "notes": ("unmeasured", "legacy"),
    "mail": ("deletable", "strict"),
    "safari": ("unmeasured", "legacy"),
    "gmail": ("placeholder", "legacy"),
    "chrome": ("unmeasured", "legacy"),
    "word": ("unmeasured", "legacy"),
    "excel": ("unmeasured", "legacy"),
    "slack": ("unmeasured", "legacy"),
    "vscode": ("unmeasured", "legacy"),
    "ghostty": ("unmeasured", "legacy"),
    "discord": ("unmeasured", "legacy"),
    "obsidian": ("unmeasured", "legacy"),
    "whatsapp": ("unmeasured", "legacy"),
    "codex": ("unmeasured", "legacy"),
}
TRAILING_CLASSES = ("placeholder", "deletable", "unmeasured")
GATES = ("strict", "legacy")
# The per-run Mail draft subject: cleanup discards only this run's draft, never
# an older "learn-from-edits check" draft (coverage item 9).
MAIL_SUBJECT = "EnviousWispr learn-from-edits check {token} (discard me)"
# The subject of the latest draft this process created, set before the draft
# exists, so a caller whose staging failed part-way (no `doc` returned,
# `paste_landing_matrix_uat.safe_cleanup`) can still discard exactly that draft.
LAST_MAIL_SUBJECT = None
LAST_MAIL_ID = None  # Mail's id for this run's open draft; cleared once Mail reports it closed
PENDING_MAIL_SUBJECT = None  # set before a draft is made; cleared once its id is known or it is proven absent
# A refused edit sends no select-all/delete: the field's identity was not re-verified, and the
# user may have switched conversations. Mail closes its draft by id instead.
NO_KEY_CLEANUP = "INSTRUMENT: the edit was refused, so no cleanup keys were sent; the test field may hold test text"
STAGED = None  # (pid, doc) of the app staged for the current row, so an error after staging still cleans up


def osa(script):
    return subprocess.run(["osascript", "-e", script], capture_output=True, text=True)


def frontmost_bundle():
    return osa('tell application "System Events" to get bundle identifier of first application process whose frontmost is true').stdout.strip()


def pid_for(bundle, app_name):
    out = osa(f'tell application "System Events" to get unix id of first application process whose bundle identifier is "{bundle}"')
    try:
        return int(out.stdout.strip())
    except ValueError:
        return find_app_pid(app_name)


def require_frontmost(bundle):
    """Every keystroke lands on the frontmost app; refuse to type anywhere else."""
    front = frontmost_bundle()
    if front.lower() != bundle.lower():
        raise d.Aborted(f"frontmost is {front!r}, not {bundle!r}; refusing to type")


def _keycode_for(character):
    """(keycode, flags) for one character, from simulate_input's own tables, or None."""
    from Quartz import kCGEventFlagMaskShift
    if character in si._SHIFT_CHARS:
        name, shift = si._SHIFT_CHARS[character], True
    elif character in si._PUNCT_CHARS:
        name, shift = si._PUNCT_CHARS[character], False
    elif character.isalpha() or character.isdigit():
        name, shift = character.lower(), character.isupper()
    else:
        name, shift = character, False
    if name not in si.KEY_CODES:
        return None
    return si.KEY_CODES[name], (kCGEventFlagMaskShift if shift else 0)


def post_to_pid(pid, keycode, flags=0):
    """One key down and up delivered to `pid` itself (CGEventPostToPid), never to whatever app
    is in front: a strict host's edit keys cannot land in another app however focus moves."""
    from Quartz import CGEventCreateKeyboardEvent, CGEventPostToPid, CGEventSetFlags
    events = [CGEventCreateKeyboardEvent(None, keycode, down) for down in (True, False)]
    if any(event is None for event in events):
        raise d.Aborted("a key event could not be created; nothing posted")
    for event in events:
        CGEventSetFlags(event, flags)  # always, including 0: new events inherit ambient modifiers
    for event in events:
        CGEventPostToPid(pid, event)
    time.sleep(0.04)  # settle: one keystroke per turn, as `press`


def press(key, bundle, guard=None, pid=None, **mods):
    """Frontmost first, then `guard` (strict hosts), then the key: the guard's AX reads are
    the last thing before the post. With `pid` (strict hosts, no modifiers) the key goes to
    that process only. False when the guard refuses (no key sent)."""
    require_frontmost(bundle)
    if guard is not None and not guard():
        return False
    if pid is not None and not mods:
        post_to_pid(pid, si.KEY_CODES[key.lower()])
        return True
    si.press_key(key, **mods)
    time.sleep(0.04)  # settle: one keystroke per event-tap turn; a burst drops keys and there is no ack per key


def type_text(text, bundle, guard=None, pid=None):
    """One check per keystroke, not per string: focus can move mid-word and the
    rest of the name would land in another app (Codex drill review). `guard`
    (strict hosts) is checked before each key too; False stops typing and is
    returned."""
    for character in text:
        # Frontmost first, then the guard right before the key: the guard re-reads focus and
        # the caret, which a separate frontmost lookup in between would leave stale.
        require_frontmost(bundle)
        if guard is not None and not guard():
            return False
        if pid is not None:
            code = _keycode_for(character)
            if code is None:
                raise d.Aborted(f"no key for {character!r}; nothing typed")
            post_to_pid(pid, *code)
            continue
        si.type_text(character)
    return True


def focused_value(pid):
    app = get_ax_app(pid)
    el = get_attr(app, "AXFocusedUIElement")
    if el is None:
        return None
    v = get_attr(el, "AXValue")
    return None if v is None else str(v)


class AXReader:
    """The live accessibility reads `field_text` and `caret_at_end` need. Each
    read answers (ok, value) so a successful empty answer stays distinct from a
    failed read; the self-test passes a stub with the same methods."""

    def attr(self, element, name):
        from ApplicationServices import AXUIElementCopyAttributeValue, kAXErrorSuccess
        err, value = AXUIElementCopyAttributeValue(element, name, None)
        return err == kAXErrorSuccess, value

    def param(self, element, name, argument):
        from ApplicationServices import AXUIElementCopyParameterizedAttributeValue, kAXErrorSuccess
        err, value = AXUIElementCopyParameterizedAttributeValue(element, name, argument, None)
        return err == kAXErrorSuccess, value

    def range_ends(self, marker_range):
        # Mail's web area refuses AXStart/EndTextMarkerForTextMarkerRange
        # (-25213, measured 2026-12-11); the range's own ends come from these.
        from ApplicationServices import AXTextMarkerRangeCopyEndMarker, AXTextMarkerRangeCopyStartMarker
        return AXTextMarkerRangeCopyStartMarker(marker_range), AXTextMarkerRangeCopyEndMarker(marker_range)


def field_text(element, ax=None):
    """(text, source) of one staged field, `source` in value | markers | unreadable.
    A web area (Mail's body) answers `AXValue` with a successful EMPTY string;
    its text comes back through `AXStringForTextMarkerRange` over
    `AXTextMarkerRangeForUIElement` (.claude/knowledge/accessibility-macos.md
    FACT: a-web-area-can-answer-an-empty-axvalue-read-it-through-text-markers).
    A failed or non-string read is unreadable, never empty."""
    ax = ax or AXReader()
    ok, value = ax.attr(element, "AXValue")
    if not ok or not isinstance(value, str):
        return None, "unreadable"
    if value != "":
        return str(value), "value"
    ok, role = ax.attr(element, "AXRole")
    if not ok:
        return None, "unreadable"  # an unknown role could be a web area holding text
    if role != "AXWebArea":
        return "", "value"
    ok, marker_range = ax.param(element, "AXTextMarkerRangeForUIElement", element)
    if not ok or marker_range is None:
        return None, "unreadable"
    ok, text = ax.param(element, "AXStringForTextMarkerRange", marker_range)
    if not ok or not isinstance(text, str):
        return None, "unreadable"
    return str(text), "markers"


def caret_at_end(element, ax=None):
    """True when the field's caret is a collapsed selection at the end of its
    text, False when it is elsewhere or a range, None when it cannot be read."""
    ax = ax or AXReader()
    ok, selection = ax.attr(element, "AXSelectedTextMarkerRange")
    if not ok or selection is None:
        return None
    ok, whole = ax.param(element, "AXTextMarkerRangeForUIElement", element)
    if not ok or whole is None:
        return None
    indexes = []
    for marker in (*ax.range_ends(selection), ax.range_ends(whole)[1]):
        ok, index = ax.param(element, "AXIndexForTextMarker", marker) if marker is not None else (False, None)
        if not ok or not isinstance(index, int):
            return None
        indexes.append(index)
    start, end, last = indexes
    return start == end == last


def same_element(a, b):
    """Two AX references name the same element (CFEqual, not Python identity)."""
    from CoreFoundation import CFEqual
    return a is not None and b is not None and bool(CFEqual(a, b))


def trailing_rule(read_back, heard, punct, log_trail, trailing_class):
    """(trail, refusal): the trailing whitespace a person deletes after
    `heard + punct`, from the host's read-back when it shows the delivered
    suffix, else the log's own trail. `refusal` names an INSTRUMENT reason and
    nothing may be typed. Raises `d.Aborted` on control whitespace (never type
    Return or Tab). See HOST_POLICY for the classes."""
    # An unmeasured host's trailing U+00A0 is refused whether or not the
    # suffix matched: nobody knows whether a person would delete it.
    if trailing_class == "unmeasured" and read_back and re.search(" [ \t\n\r ]*$", read_back):
        return None, "trailing no-break space on an unmeasured host"
    trail = log_trail
    if read_back and read_back.rstrip("  \t\n\r").endswith(heard + punct):
        host_trail = re.search(r"([ \t\n\r ]*)$", read_back).group(1)
        if any(character not in (" ", " ") for character in host_trail):
            raise d.Aborted("the host appended control whitespace after the text; refusing to type Return or Tab")
        trail = host_trail.replace(" ", "") if trailing_class == "placeholder" else host_trail
    # Only a `deletable` host may leave a U+00A0 to delete; elsewhere it refuses as before.
    allowed = (" ", " ") if trailing_class == "deletable" else (" ",)
    if any(character not in allowed for character in trail):
        raise d.Aborted("the delivered text ends in control whitespace; refusing to type Return or Tab")
    return trail, None


def fix_landed(after, expected, prefix=None):
    """The field now ends in the typed fix as a whole word: a stray letter left
    before it ("SSaurabh", #3948) fails. U+00A0 and space count alike. With
    `prefix` (the field before the delivered suffix, read by the edit gate) the
    whole field must be exactly that prefix plus the fix."""
    if after is None:
        return False
    after, expected = after.replace(" ", " "), expected.replace(" ", " ")
    if prefix is not None:
        return after == prefix.replace(" ", " ") + expected
    if not after.endswith(expected):
        return False
    before = after[: len(after) - len(expected)]
    return before == "" or before[-1].isspace()


def strict_mode_refusal(args):
    """The one flow a `strict` host supports is the default suffix edit with
    `--then stay`; every other mode acts on focus by bundle only and is not
    verified against the staged field (§3.1). Returns the refused mode or None."""
    if args.paragraph:
        return "--paragraph"
    if args.half:
        return "--half"
    if args.send_fast:
        return "--send-fast"
    if args.send_after is not None:
        return "--send-after"
    if args.then != "stay":
        return f"--then {args.then}"
    return None


def strict_edit_refusal(element, pid, heard, punct, trail, ax=None):
    """The edit gate before the first Backspace on a `strict` host: focus on
    the staged element, a fresh read ending in the delivered suffix and its
    trailing run, and a collapsed caret at that end. Returns the INSTRUMENT
    reason or None."""
    if not same_element(get_attr(get_ax_app(pid), "AXFocusedUIElement"), element):
        return "the focused field is not the staged field", None
    text, source = field_text(element, ax)
    if source == "unreadable" or text is None:
        return "web area unreadable", None
    if not text.endswith(heard + punct + trail):
        return "host text does not confirm the delivered suffix", None
    start = len(text) - len(heard + punct + trail)
    if start > 0 and (text[start - 1].isalnum() or text[start - 1] == "_"):
        # Backspace would delete only the end of a longer word ("asorab").
        return "the delivered word is joined to earlier text", None
    caret = caret_at_end(element, ax)
    if caret is None:
        return "the caret could not be read", None
    if not caret:
        return "the caret is not at the end of the text", None
    return None, text[:start]


def final_text_from_log(mark):
    """The text the app delivered, reconstructed from the CORRECTION_DEBUG
    chain (RAW ASR, then every step's OUT) plus the cursor repair's trailing
    space. Used where the destination's field cannot be read back."""
    text = None
    trailing_space = False
    # The reader returns physical lines; an unstamped line continues the entry before it (a
    # multi-line polish, code-uat.md). Rejoin them so the whole OUT payload is parsed.
    # Markers are matched on the stamped first line only: dictated text on a continuation line
    # can quote a marker and must stay text.
    entries = []
    for physical in w.log_entries_since(mark):
        if entries and app_log._line_timestamp(physical) is None:
            entries[-1][1].append(physical)
        else:
            entries.append((physical, []))
    for first, more in entries:
        for pattern in (r"CORRECTION_DEBUG \[RAW ASR\] (.*)$", r"CORRECTION_DEBUG \[[^\]]+\] OUT: (.*)$"):
            m = re.search(pattern, first)
            if m:
                text = "\n".join([m.group(1)] + more)
        if "CURSOR_REPAIR" in first and "trailing_space" in first:
            trailing_space = True
    if text is None:
        return None
    return text + (" " if trailing_space and not text.endswith(" ") else "")


COMPOSE_LABELS = ("message ", "message#", "type a message", "type to ")


def codex_composer(win):
    """#3368: the Codex composer, the window's one text area. It sits at depth 30 in a new chat
    and 31 in an open chat (measured 2026-10-20), past `compose_box`'s walk."""
    if win is None:
        return None
    areas = []
    def walk(el, depth):
        if depth > 60:
            return
        if get_attr(el, "AXRole") == "AXTextArea":
            areas.append(el)
        for child in (get_attr(el, "AXChildren") or []):
            walk(child, depth + 1)
    walk(win, 0)
    return areas[0] if len(areas) == 1 else None


def compose_box(win):
    """The chat composer among a window's text areas: the one whose label names
    a message, or the only text area there is; None when ambiguous."""
    if win is None:
        return None
    areas = []
    def walk(el, depth):
        if depth > 30:
            return
        if get_attr(el, "AXRole") == "AXTextArea":
            areas.append(el)
        for child in (get_attr(el, "AXChildren") or []):
            walk(child, depth + 1)
    walk(win, 0)
    labelled = []
    for area in areas:
        label = (str(get_attr(area, "AXDescription") or "") + " " + str(get_attr(area, "AXPlaceholderValue") or "")).lower()
        if any(label.startswith(k) or (" " + k) in label for k in COMPOSE_LABELS):
            labelled.append(area)
    # Exactly one labelled composer, or exactly one text area at all; tree order
    # alone is no proof of a composer (Codex drill round 5).
    if len(labelled) == 1:
        return labelled[0]
    if not labelled and len(areas) == 1:
        return areas[0]
    return None


def place_caret(pid, offset, bundle):
    """Put the caret at a UTF-16 offset of the focused field through its
    selected range (the caret is a zero-length selection). Returns False when
    the host refuses, so the caller can say so instead of typing blind."""
    from ApplicationServices import AXValueCreate, kAXValueCFRangeType
    from Foundation import NSRange
    require_frontmost(bundle)
    app = get_ax_app(pid)
    el = get_attr(app, "AXFocusedUIElement")
    if el is None:
        return False
    value = AXValueCreate(kAXValueCFRangeType, NSRange(offset, 0))
    if not set_attr(el, "AXSelectedTextRange", value):
        return False
    time.sleep(0.3)  # settle: the caret moves; no ack
    return True


def click_into(element, what, bundle):
    """Put the caret in a text field the way a person does: one click in its
    middle. Setting `AXFocused` through accessibility leaves some hosts (Mail's
    web body, Chrome's contenteditable) with no focused TEXT element, and the
    paste cascade then falls to clipboard-only (measured 2026-09-20)."""
    require_frontmost(bundle)
    frame = element_frame(element)
    if not frame:
        raise d.Aborted(f"{what}: no frame to click")
    si.click(frame["x"] + frame["width"] / 2, frame["y"] + min(frame["height"] / 2, 40))
    time.sleep(0.5)  # settle: the click lands and the caret appears; no ack


def mail_compose_windows(app_el, subject):
    """This run's compose window only: the exact per-run subject (MAIL_SUBJECT).
    None when Mail's window list or a window title cannot be read, so an
    unreadable list is never taken as "no draft left"."""
    windows = get_attr(app_el, "AXWindows")
    if windows is None:
        return None
    titles = [get_attr(win, "AXTitle") for win in windows]
    matches = [win for win, title in zip(windows, titles) if title is not None and str(title) == subject]
    if not matches and any(title is None or str(title) == "" for title in titles):
        # An unreadable or empty title could be this run's draft: absence is not confirmed.
        return None
    return matches


def dismiss_mail_alerts(app_el, subject):
    """Mail can hang an alert sheet on a new compose window (on this Mac: the
    iCloud "Update Your Forward To Email Address" notice). While the sheet is
    up the focused element is the sheet, the paste cascade sees no text
    element, and the take falls to clipboard-only (measured 2026-09-20).
    Press its OK; a sheet with more than one button is left alone."""
    for win in mail_compose_windows(app_el, subject) or []:
        sheet = find_element(win, role="AXSheet", max_depth=4)
        if sheet is None:
            continue
        buttons = [c for c in (get_attr(sheet, "AXChildren") or []) if get_attr(c, "AXRole") == "AXButton"]
        if len(buttons) == 1:
            perform_action(buttons[0], "AXPress")
            time.sleep(0.5)  # settle: the sheet slides away; no ack


MAIL_STEP_TIMEOUT = 4.0  # one Apple event to Mail; a Mail that stops answering must not hold up restores
MAIL_CLEANUP_DEADLINE = 12.0  # the whole close-and-prove, all attempts


_MAIL_DEADLINE = None  # monotonic end of the current cleanup; every Mail call is capped by it


def mail_osa(script):
    """`osa` for cleanup, bounded by the step timeout and the cleanup's remaining time: None when
    Mail does not answer in time."""
    timeout = MAIL_STEP_TIMEOUT
    if _MAIL_DEADLINE is not None:
        timeout = min(timeout, _MAIL_DEADLINE - time.monotonic())
        if timeout <= 0:
            return None
    try:
        return subprocess.run(["osascript", "-e", script], capture_output=True, text=True,
                              timeout=timeout)
    except subprocess.TimeoutExpired:
        return None


def _quiet_print(text):
    """A diagnostic that can never stop the restores (a closed stdout raises on print)."""
    try:
        print(text, flush=True)
    except Exception:
        pass


def mail_draft_count(message_id):
    """How many open outgoing messages carry Mail's own id for this run's draft, or None when
    Mail cannot say. The id is fixed when the draft is made and survives a renamed subject."""
    out = mail_osa(f'tell application "Mail" to count (every outgoing message whose id is {int(message_id)})')
    try:
        return int(out.stdout.strip()) if out is not None and out.returncode == 0 else None
    except ValueError:
        return None


def resolve_pending_mail_draft():
    """A draft whose id never came back, found by this run's unique subject: its id, "absent"
    (proven not created), or None (Mail cannot say, or more than one match)."""
    global PENDING_MAIL_SUBJECT, LAST_MAIL_ID
    found = mail_osa(f'tell application "Mail" to get id of every outgoing message whose subject is "{PENDING_MAIL_SUBJECT}"')
    if found is None or found.returncode != 0:
        return None
    ids = [part.strip() for part in found.stdout.split(",") if part.strip()]
    if not ids:
        PENDING_MAIL_SUBJECT = None
        return "absent"
    if len(ids) == 1 and ids[0].isdigit():
        # The id is stored before the subject is dropped: an interrupt between them never loses
        # both handles.
        LAST_MAIL_ID = int(ids[0])
        PENDING_MAIL_SUBJECT = None
        return LAST_MAIL_ID
    return None


def discard_mail_drafts(message_id=None):
    """Close this run's draft without saving, by the id Mail gave it at creation (never by title,
    so no other draft is touched and a renamed draft is never read as closed). `message_id`
    defaults to the draft this process made last; with none there is nothing of ours. True only
    when Mail reports no open message with that id. Safe to call again: a closed id is a no-op."""
    global _MAIL_DEADLINE
    _MAIL_DEADLINE = time.monotonic() + MAIL_CLEANUP_DEADLINE
    try:
        return _discard_mail_drafts(message_id)
    finally:
        _MAIL_DEADLINE = None


def _discard_mail_drafts(message_id):
    global LAST_MAIL_ID
    if message_id is None and LAST_MAIL_ID is None and PENDING_MAIL_SUBJECT is not None:
        resolved = resolve_pending_mail_draft()
        if resolved == "absent":
            return True
        if resolved is None:
            return False  # a draft may exist and cannot be identified: unverified
    message_id = LAST_MAIL_ID if message_id is None else message_id
    if message_id is None:
        return True
    while time.monotonic() < _MAIL_DEADLINE:
        mail_osa(f'tell application "Mail" to close (every outgoing message whose id is {int(message_id)}) saving no')
        time.sleep(0.5)  # settle: Mail closes the window; no ack
        if mail_draft_count(message_id) == 0:
            if message_id == LAST_MAIL_ID:
                LAST_MAIL_ID = None
            return True
    return False


def wait_frontmost(bundle, deadline=6.0):
    return d.wait_for(f"{bundle} frontmost", lambda: frontmost_bundle().lower() == bundle.lower(), deadline=deadline)


# ---------------------------------------------------------------- staging --

def stage(app):
    """Open a fresh, focused text field in `app`; return (pid, doc path or None)."""
    bundle, name, kind = APPS[app]
    if app == "textedit":
        path = d.new_doc("matrix")
        return find_app_pid("TextEdit"), path
    if app == "safari":
        with open(LOCAL_PAGE, "w") as fh:
            fh.write('<!doctype html><meta charset="utf-8"><title>ew lfe matrix</title>'
                     '<body style="font:18px sans-serif;padding:24px">'
                     '<p>Learn-from-edits browser check (local page, nothing is sent anywhere).</p>'
                     '<textarea id="t" autofocus rows="6" cols="70"></textarea>'
                     '<script>document.getElementById("t").focus()</script></body>')
        subprocess.run(["open", "-a", name, LOCAL_PAGE], check=True)
        pid = d.wait_for(f"{name} running", lambda: pid_for(bundle, name), deadline=10.0)
        if not pid:
            raise d.Aborted(f"{app}: did not start")
        activate_app(pid)
        if not wait_frontmost(bundle):
            raise d.Aborted(f"{app}: never became frontmost")
        time.sleep(2.0)  # settle: the local page loads; a file:// load has no observable ack from here
        # The page asks for autofocus, but Safari leaves focus in the ADDRESS BAR (measured
        # 2026-09-23: AXTextField holding the file URL), where a take would land. Require this
        # page to be the active tab, then click into its text area as a person does (setting
        # AXFocused did not move Safari's focus), and confirm focus is there.
        from urllib.parse import unquote, urlsplit

        def require_local_page():
            tab = osa('tell application "Safari" to get URL of current tab of front window')
            url = urlsplit(tab.stdout.strip())
            if (tab.returncode != 0 or url.scheme != "file"
                    or os.path.realpath(unquote(url.path)) != os.path.realpath(LOCAL_PAGE)):
                raise d.Aborted("safari: the local staging page is not the active tab")

        require_local_page()
        # Waited for, not assumed: Safari publishes the page's AX tree after the load (measured
        # 2026-09-23: absent at 2 s, present seconds later).
        def page_area():
            window = get_attr(get_ax_app(pid), "AXFocusedWindow")
            return find_element(window, role="AXTextArea", max_depth=60) if window is not None else None
        area = d.wait_for("the page's text area in the AX tree", page_area, deadline=10.0)
        if area is None:
            raise d.Aborted("safari: the page's text area was not found")
        require_local_page()  # the wait above can outlast a tab switch: recheck before clicking
        click_into(area, "the page's text area", bundle)
        from CoreFoundation import CFEqual
        focused = get_attr(get_ax_app(pid), "AXFocusedUIElement")
        if focused is None or not CFEqual(focused, area):  # the SAME element it clicked
            raise d.Aborted("safari: focus did not reach the page's text area")
        require_local_page()
        return pid, None
    if app == "chrome":
        with open(LOCAL_PAGE, "w") as fh:
            fh.write('<!doctype html><meta charset="utf-8"><title>ew lfe matrix</title>'
                     '<body style="font:18px sans-serif;padding:24px">'
                     '<p>Learn-from-edits browser check (local page, nothing is sent anywhere).</p>'
                     '<textarea id="t" autofocus rows="6" cols="70"></textarea></body>')
        subprocess.run(["open", "-a", name, LOCAL_PAGE], check=True)
        pid = d.wait_for("Chrome running", lambda: pid_for(bundle, name), deadline=10.0)
        activate_app(pid)
        if not wait_frontmost(bundle):
            raise d.Aborted("chrome: never became frontmost")
        def page_area():
            window = get_attr(get_ax_app(pid), "AXFocusedWindow")
            if window is None or "ew lfe matrix" not in str(get_attr(window, "AXTitle") or ""):
                return None
            return find_element(window, role="AXTextArea", max_depth=60)
        area = d.wait_for("the local page's text area", page_area, deadline=12.0)
        if area is None:
            raise d.Aborted("chrome: the local staging page is not the front tab, or its text area was not found")
        click_into(area, "the page's text area", bundle)
        return pid, None
    if app == "gmail":
        subprocess.run(["open", "-a", name, GMAIL_COMPOSE], check=True)
        pid = d.wait_for(f"{name} running", lambda: pid_for(bundle, name), deadline=10.0)
        if not pid:
            raise d.Aborted("gmail: Chrome did not start")
        activate_app(pid)
        if not wait_frontmost(bundle):
            raise d.Aborted("gmail: Chrome never became frontmost")
        app_el = get_ax_app(pid)
        # The compose opens with the To field focused; the body is the one
        # multi-line text area of the page. Nothing here presses Return or
        # Cmd+Return (send).
        # Measured 2026-09-20: the body is the `AXTextArea` described "Message
        # Body" at depth 28; the page also carries a "Describe your message"
        # text area (the AI prompt) that a role-only search can find first.
        body = d.wait_for("the Gmail message body", lambda: (lambda win: find_element(win, role="AXTextArea", description="Message Body", max_depth=40) if win is not None else None)(get_attr(app_el, "AXFocusedWindow")), deadline=45.0)
        if body is None:
            raise d.Aborted("gmail: no message body in the compose page (signed out, or the page did not load)")
        click_into(body, "gmail body", bundle)
        return pid, None
    if app == "word":
        osa('tell application "Microsoft Word" to activate')
        pid = d.wait_for("Word running", lambda: pid_for(bundle, name), deadline=20.0)
        activate_app(pid)
        if not wait_frontmost(bundle, deadline=15.0):
            raise d.Aborted("word: never became frontmost")
        time.sleep(1.5)  # settle: Word's start gallery may be up; Cmd+N works from it and from a document
        press("n", bundle, cmd=True)
        time.sleep(2.5)  # settle: the blank document opens with its body focused; Word exposes no ack
        return pid, None
    if app == "excel":
        osa('tell application "Microsoft Excel" to activate')
        pid = d.wait_for("Excel running", lambda: pid_for(bundle, name), deadline=20.0)
        activate_app(pid)
        if not wait_frontmost(bundle, deadline=15.0):
            raise d.Aborted("excel: never became frontmost")
        time.sleep(1.5)  # settle: Excel's start gallery may be up; Cmd+N works from it and from a workbook
        press("n", bundle, cmd=True)
        time.sleep(2.5)  # settle: the blank workbook opens with A1 selected; Excel exposes no ack
        return pid, None
    if app == "notes":
        osa('tell application "Notes" to activate')
        pid = d.wait_for("Notes running", lambda: pid_for(bundle, name), deadline=10.0)
        if not wait_frontmost(bundle):
            raise d.Aborted("notes: never became frontmost")
        press("n", bundle, cmd=True)
        time.sleep(1.5)  # settle: the new note opens with its body focused; Notes exposes no ack for the new document
        return pid, None
    if app == "mail":
        global LAST_MAIL_SUBJECT, LAST_MAIL_ID, PENDING_MAIL_SUBJECT
        if (LAST_MAIL_ID is not None or PENDING_MAIL_SUBJECT is not None) and not discard_mail_drafts():
            # One unresolved draft at a time: a new id would replace the only handle on it.
            raise d.Aborted(f"mail: this run's earlier draft (id {LAST_MAIL_ID}) is still open; not staging another")
        osa('tell application "Mail" to activate')
        pid = d.wait_for("Mail running", lambda: pid_for(bundle, name), deadline=10.0)
        # A per-run subject, so lookup and cleanup touch only this run's draft.
        subject = LAST_MAIL_SUBJECT = PENDING_MAIL_SUBJECT = MAIL_SUBJECT.format(token=uuid.uuid4().hex[:10])
        made = osa(f'tell application "Mail" to return id of (make new outgoing message with properties {{subject:"{subject}", visible:true}})')
        try:
            # Cleanup closes the draft by this id: it survives a renamed subject and names no
            # other draft (measured 2026-12-11: id stable across a subject change, gone after close).
            LAST_MAIL_ID, PENDING_MAIL_SUBJECT = int(made.stdout.strip()), None
        except ValueError:
            # The draft may exist without its id coming back: cleanup resolves it by this run's
            # unique subject (PENDING_MAIL_SUBJECT), or reports it unverified.
            raise d.Aborted(f"mail: no id for the new draft ({made.stderr.strip()!r})")
        activate_app(pid)
        if not wait_frontmost(bundle):
            raise d.Aborted("mail: never became frontmost")
        app_el = get_ax_app(pid)
        def compose_body():
            # The compose window is not always the focused one right after the
            # AppleScript returns; look through every Mail window for this
            # run's draft and take its body.
            for win in mail_compose_windows(app_el, subject) or []:
                # Mail's body is a web view (`AXWebArea` described "message
                # body"), not an `AXTextArea`; measured 2026-09-20.
                area = find_element(win, role="AXWebArea", description="message body", max_depth=25)
                if area is not None:
                    perform_action(win, "AXRaise")
                    return area
            return None
        body = d.wait_for("the compose body", compose_body, deadline=12.0)
        if body is None:
            raise d.Aborted("mail: no body text area in the compose window")
        dismiss_mail_alerts(app_el, subject)
        click_into(body, "mail body", bundle)
        # The staged body and this run's subject travel as the `doc`: the
        # strict gate reads and checks this element, cleanup discards this draft.
        return pid, {"body": body, "subject": subject, "id": LAST_MAIL_ID}
    if app in ("slack", "discord", "whatsapp", "obsidian", "vscode"):
        osa(f'tell application "{name}" to activate')
        pid = d.wait_for(f"{name} running", lambda: pid_for(bundle, name), deadline=15.0)
        activate_app(pid)
        if not wait_frontmost(bundle, deadline=15.0):
            raise d.Aborted(f"{app}: never became frontmost")
        app_el = get_ax_app(pid)
        # Ask the host to expose its tree, as the feature itself does.
        set_attr(app_el, "AXManualAccessibility", True)
        time.sleep(0.6)  # settle: the Electron tree appears after the opt-in; no ack
        if app == "vscode":
            press("n", bundle, cmd=True)
            time.sleep(1.2)  # settle: the untitled editor opens and takes focus; no ack
        elif app == "obsidian":
            press("n", bundle, cmd=True)
            time.sleep(1.2)  # settle: the new note opens with its title focused; no ack
            press("down", bundle)  # into the body
            time.sleep(0.3)  # settle: caret moves into the body; no ack
        else:
            # Chat compose box, by its label, then CLICKED into (the founder saw
            # the drill land in Discord's search box and miss WhatsApp's box
            # entirely when it took the first text area and set AXFocused):
            # Discord "Message #channel", Slack "Message to …", WhatsApp "Type a
            # message". With no labelled box the LAST text area in the window is
            # the composer (search boxes come first in the tree). Electron
            # trees materialise lazily, so the search is retried for a few
            # seconds. Nothing here presses Return.
            box = d.wait_for("the chat compose box", lambda: compose_box(get_attr(app_el, "AXFocusedWindow")), deadline=8.0)
            if box is None:
                raise d.Aborted(f"{app}: no compose box in the front window; open a conversation")
            if app == "slack":
                # Founder 2026-09-30: Slack is his WORK account. Type only into his own
                # self-DM, whose composer Slack labels with "(you)"; any other open
                # conversation refuses before a single key. Nothing here ever sends.
                label = (str(get_attr(box, "AXDescription") or "") + " " + str(get_attr(box, "AXPlaceholderValue") or "")).lower()
                if "(you)" not in label:
                    raise d.Aborted(f"slack: the open conversation is not the self-DM (composer label {label.strip()!r}); refusing to type in a work conversation")
            click_into(box, f"{app} compose box", bundle)
        return pid, None
    if app == "codex":
        # #3368. `open -b` brings the app's window to this Space (AXWindows is empty while it is on
        # another one). Then one click on the sidebar's "New chat" button, never a key: the File
        # menu's "New Temporary Chat" pressed by AX left the window on the open thread (measured
        # 2026-10-19), and that thread can be a live Codex task. The new chat must be proven
        # before any key: the window title is the app's name, not a thread's, and the composer holds
        # only its placeholder. Nothing here presses Return, so nothing is sent.
        subprocess.run(["open", "-b", bundle], check=True)
        pid = d.wait_for(f"{name} running", lambda: pid_for(bundle, name), deadline=15.0)
        if not wait_frontmost(bundle, deadline=10.0):
            raise d.Aborted("codex: never became frontmost")
        app_el = get_ax_app(pid)
        window = d.wait_for("the Codex window", lambda: get_attr(app_el, "AXFocusedWindow"), deadline=10.0)
        if window is None:
            raise d.Aborted("codex: no focused window")
        # Founder 2026-10-20: one test chat per run, not a new chat per round. A later round
        # reuses the chat this run already used, proven by its title, when its composer is empty.
        if CODEX_TEST_CHAT and str(get_attr(window, "AXTitle") or "") == CODEX_TEST_CHAT:
            box = codex_composer(window)
            if box is not None and str(get_attr(box, "AXValue") or "").strip() in (
                    "", str(get_attr(box, "AXDescription") or "").strip()):
                click_into(box, "codex composer", bundle)
                return pid, None
        if CODEX_THREAD:
            # `--codex-thread`: an existing (test) chat, opened from the sidebar, so a later
            # `--then newchat` really leaves a conversation.
            button = find_element(window, role="AXButton", title=CODEX_THREAD, max_depth=40)
            if button is None:
                raise d.Aborted(f"codex: no sidebar chat titled {CODEX_THREAD!r}")
            click_into(button, "codex sidebar chat", bundle)
            def thread_composer():
                win = get_attr(app_el, "AXFocusedWindow")
                if win is None or str(get_attr(win, "AXTitle") or "") != CODEX_THREAD:
                    return None
                box = codex_composer(win)
                if box is None:
                    return None
                value = str(get_attr(box, "AXValue") or "").strip()
                return box if value in ("", str(get_attr(box, "AXDescription") or "").strip()) else None
            box = d.wait_for("the chat's empty composer", thread_composer, deadline=10.0)
            if box is None:
                raise d.Aborted(f"codex: chat {CODEX_THREAD!r} did not open with an empty composer; refusing to type")
            click_into(box, "codex composer", bundle)
            return pid, None
        before = str(get_attr(window, "AXTitle") or "")
        button = find_element(window, role="AXButton", title="New chat", max_depth=30)
        if button is None:
            raise d.Aborted("codex: no New chat button in the sidebar")
        # A real click: the button lists no AX actions, and AXPress did nothing (measured 2026-10-19).
        click_into(button, "codex New chat button", bundle)
        def new_chat_composer():
            win = get_attr(app_el, "AXFocusedWindow")
            # A new chat's window is titled with the app's name; a thread's with the thread's.
            if win is None or str(get_attr(win, "AXTitle") or "") != name:
                return None
            # The composer is the window's one text area; while empty its AXValue is its own
            # placeholder, which is also its AXDescription ("Do anything" in a new chat, "Work with
            # Codex" in a thread; measured 2026-10-19).
            box = codex_composer(win)
            if box is None:
                return None
            value = str(get_attr(box, "AXValue") or "").strip()
            return box if value in ("", str(get_attr(box, "AXDescription") or "").strip()) else None
        box = d.wait_for("a new chat with an empty composer", new_chat_composer, deadline=10.0)
        if box is None:
            raise d.Aborted(f"codex: New chat did not leave thread {before!r} for an empty composer; refusing to type")
        click_into(box, "codex composer", bundle)
        return pid, None
    if app == "ghostty":
        osa('tell application "Ghostty" to activate')
        pid = d.wait_for("Ghostty running", lambda: pid_for(bundle, name), deadline=10.0)
        activate_app(pid)
        if not wait_frontmost(bundle):
            raise d.Aborted("ghostty: never became frontmost")
        # A FRESH window with a fresh shell, never the frontmost existing one:
        # the founder's live sessions (Claude Code, servers) run in this app,
        # and the 2026-09-20 run typed into one of them.
        press("n", bundle, cmd=True)
        time.sleep(1.5)  # settle: the new window opens with its shell prompt; no ack
        require_frontmost(bundle)
        press("u", bundle, ctrl=True)  # clear any partial line; never Return
        return pid, None
    raise d.Aborted(f"no staging for {app}")


def cleanup(app, pid, doc):
    bundle, name, kind = APPS[app]
    try:
        if app == "textedit":
            d.close_doc(doc)
            return
        activate_app(pid)
        if not wait_frontmost(bundle):
            raise d.Aborted(f"cleanup: {app} never became frontmost; its field may still hold the test text")
        if app == "ghostty":
            press("u", bundle, ctrl=True)
            press("w", bundle, cmd=True)  # close the window this run opened
            return
        if app == "codex" and CODEX_THREAD:
            # A `--then newchat` round left the draft in the test chat: go back and clear it there.
            app_el = get_ax_app(pid)
            window = get_attr(app_el, "AXFocusedWindow")
            row = find_element(window, role="AXButton", title=CODEX_THREAD, max_depth=40) if window is not None else None
            if row is None:
                raise d.Aborted(f"cleanup: no sidebar chat titled {CODEX_THREAD!r}; its draft may remain")
            click_into(row, "codex sidebar chat", bundle)
            box = d.wait_for("the test chat's composer", lambda: (lambda win: codex_composer(win) if win is not None and str(get_attr(win, "AXTitle") or "") == CODEX_THREAD else None)(get_attr(app_el, "AXFocusedWindow")), deadline=10.0)
            if box is None:
                raise d.Aborted("cleanup: the test chat's composer was not found; its draft may remain")
            click_into(box, "codex composer", bundle)
        if app == "mail":
            # No select-all or delete: focus may have moved to another draft or the inbox, where
            # those keys erase someone's text or trash messages. Don't Save on this run's exact
            # draft drops the text with it.
            if not discard_mail_drafts(message_id=(doc or {}).get("id")):
                raise d.Aborted("cleanup: a Mail draft window is still open")
            return
        press("a", bundle, cmd=True)
        press("backspace", bundle)
        if app == "notes":
            press("w", bundle, cmd=True)  # an empty note is dropped by Notes
        elif app in ("vscode", "obsidian"):
            press("w", bundle, cmd=True)
            time.sleep(0.6)  # settle: a "don't save" sheet may follow; no ack
            press("d", bundle, cmd=True)  # VS Code: Don't Save (Obsidian has no sheet; Cmd+D is harmless there)
        elif app == "safari":
            press("w", bundle, cmd=True)
        elif app == "chrome":
            window = get_attr(get_ax_app(pid), "AXFocusedWindow")
            if window is not None and "ew lfe matrix" in str(get_attr(window, "AXTitle") or ""):
                press("w", bundle, cmd=True)  # only the local page's own tab
        elif app == "gmail":
            # Closing a compose tab with a draft fires Chrome's "Leave site?"
            # dialog, which then blocks every later stage (founder, 2026-09-20).
            # Discard the draft through the page's own button first (its label
            # starts "Discard draft"; the Send button sits beside it and is
            # never touched), then close the tab; a stray dialog is answered
            # with Leave.
            app_el = get_ax_app(pid)

            def discard_button():
                window = get_attr(app_el, "AXFocusedWindow")
                return find_button_by_prefix(window, "Discard draft", max_depth=40) if window is not None else None

            discard = d.wait_for("Gmail's Discard draft button", discard_button, deadline=5.0)
            if discard is None:
                raise d.Aborted("cleanup: Gmail's Discard draft button was not found; a draft may remain")
            # A real click: Gmail's toolbar buttons ignore the accessibility
            # press (measured 2026-09-20, the compose stayed open). In the
            # stand-alone compose page (`view=cm`) the discard empties the body
            # and Gmail then tries to close the window, which Chrome turns into
            # an OK/Cancel confirm ("mail.google.com says"); OK is the answer
            # that leaves nothing behind. Done when the body reads empty.
            click_into(discard, "Gmail Discard draft", bundle)

            def body_empty():
                window = get_attr(app_el, "AXFocusedWindow")
                ok = find_element(window, role="AXButton", title="OK", max_depth=8) if window is not None else None
                if ok is not None:
                    # Chrome's dialog buttons ignore the accessibility press too.
                    click_into(ok, "Chrome confirm OK", bundle)
                    return None
                area = find_element(window, role="AXTextArea", description="Message Body", max_depth=40) if window is not None else None
                if area is None:
                    return True
                return str(get_attr(area, "AXValue") or "").strip() == "" or None

            if not d.wait_for("the Gmail draft to be discarded", body_empty, deadline=10.0):
                raise d.Aborted("cleanup: the Gmail body still holds text after Discard draft")
            # Gmail may have closed its own tab on OK; Cmd+W only while the
            # compose tab is still the front one, never on the founder's tabs.
            window = get_attr(app_el, "AXFocusedWindow")
            front_title = str(get_attr(window, "AXTitle") or "") if window is not None else ""
            if "Compose Mail" not in front_title:
                return
            press("w", bundle, cmd=True)
            time.sleep(0.8)  # settle: a "Leave site?" dialog may appear; no ack
            win = get_attr(app_el, "AXFocusedWindow")
            leave = find_element(win, role="AXButton", title="Leave", max_depth=12) if win is not None else None
            if leave is not None:
                perform_action(leave, "AXPress")
        elif app in ("word", "excel"):
            press("w", bundle, cmd=True)
            app_el = get_ax_app(pid)
            btn = d.wait_for("the Don't Save button", lambda: (lambda win: find_element(win, role="AXButton", title="Don't Save", max_depth=10) if win is not None else None)(get_attr(app_el, "AXFocusedWindow")), deadline=5.0)
            if btn is not None:
                perform_action(btn, "AXPress")
    except d.Aborted:
        raise


# ---------------------------------------------------------------- the arm --

def remember_codex_chat(pid):
    """The title of the chat a Codex round used, so the next round reuses it (founder 2026-10-20)."""
    global CODEX_TEST_CHAT
    time.sleep(2.0)  # settle: Codex names a chat after its first send; no ack
    window = get_attr(get_ax_app(pid), "AXFocusedWindow")
    CODEX_TEST_CHAT = str(get_attr(window, "AXTitle") or "") if window is not None else None


def run_app(app, args):
    bundle, name, kind = APPS[app]
    row = {"app": app, "bundle": bundle, "kind": kind}
    trailing_class, gate = HOST_POLICY[app]
    strict = gate == "strict"
    if strict:
        refused = strict_mode_refusal(args)
        if refused:
            row["outcome"] = f"INSTRUMENT: mode not supported on {name} ({refused})"
            return row, None, None
    global STAGED
    STAGED = None
    pid, doc = stage(app)
    STAGED = (pid, doc)
    row["pid"] = pid
    require_frontmost(bundle)
    w.declare_paste_target(bundle)  # #3764: the take gate checks this target before and after
    mark = d.log_mark()
    if args.send_after is not None:
        sentence = SEND_SENTENCE
    elif args.then == "send":
        sentence = SEND_FIX_SENTENCE
    else:
        sentence = PARAGRAPH if args.paragraph else SENTENCE
    clip = w.tts(sentence, engine="say")
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        sends = args.send_after is not None or args.then == "send"
        recorded_ok = w.test_recording(audio=clip, expect="okay" if sends else EXPECT, timeout=45.0)
    if not recorded_ok:
        # #3969 cloud review: a carrier that did not come back as dictated is
        # an instrument failure, never a row outcome.
        row["outcome"] = f"INSTRUMENT: the recording check failed (expected {('okay' if sends else EXPECT)!r} in the delivered text)"
        return row, pid, doc
    cascade = d.wait_for("the paste cascade line", lambda: re.search(r"Paste cascade: tier=([^,\s]+), app=([^,\s]+)", d.log_since(mark)), deadline=20.0)
    if not cascade:
        row["outcome"] = "INSTRUMENT: no paste cascade line"
        return row, pid, doc
    row["paste_tier"], row["paste_app"] = cascade.group(1), cascade.group(2)
    if args.send_after is not None:
        # #3368: a person who sends at once. Return is pressed only here, only in Codex (main()
        # refuses any other app), and only after the paste is proven to be in Codex.
        if cascade.group(2).lower() != bundle.lower():
            row["outcome"] = f"INSTRUMENT: paste went to {cascade.group(2)}"
            return row, pid, doc
        time.sleep(args.send_after / 1000.0)  # the measured gap between the paste and the send
        press("return", bundle)
        remember_codex_chat(pid)
        row["sent_after_ms"] = args.send_after
        row["outcome"] = "sent"
        return row, pid, doc
    tag = f"{app}-{args.then}{'-half' if args.half else ''}"
    time.sleep(0.8)  # settle: the pasted text renders before the proof screenshot; no ack
    row["shot_pasted"] = (
        args.screenshots and d.screenshot(f"{tag}-1-pasted.png") and f"{tag}-1-pasted.png"
    )
    if cascade.group(2).lower() != bundle.lower():
        row["outcome"] = f"INSTRUMENT: paste went to {cascade.group(2)}"
        return row, pid, doc
    time.sleep(1.2)  # settle: the paste lands and the watcher captures; the capture itself logs nothing on success
    logged = final_text_from_log(mark)
    if strict:
        # The staged element, never whatever holds focus: identity first.
        if not same_element(get_attr(get_ax_app(pid), "AXFocusedUIElement"), doc["body"]):
            row["outcome"] = "INSTRUMENT: the focused field is not the staged field"
            return row, pid, doc
        read_back, row["read_back_source"] = field_text(doc["body"])
        if row["read_back_source"] == "unreadable":
            row["outcome"] = "INSTRUMENT: web area unreadable"
            return row, pid, doc
    else:
        read_back = focused_value(pid)
        row["read_back_source"] = "value"
    row["delivered_log"] = logged
    row["delivered_ax"] = read_back
    # The fix is measured on the text the APP delivered (the log), never on the
    # host's read-back: a contenteditable (Gmail) appends its own no-break
    # space for the caret, which is not a character a person deletes; counting
    # it made the drill eat the space before the word ("to SORAT" ->
    # "toSaurabh", which the judge rightly refused, 2026-09-20). The read-back
    # only confirms the paste landed.
    if strict and not logged:
        # The log is the independent record of what was pasted; the staged body alone could
        # hold someone else's text, so it never names the word to replace.
        row["outcome"] = "INSTRUMENT: delivered text unknown (no correction trace in the log)"
        return row, pid, doc
    text = logged or read_back
    if not text:
        row["outcome"] = "INSTRUMENT: delivered text unknown"
        return row, pid, doc
    if args.paragraph:
        # The misheard word sits between two anchors in the middle of the text.
        m = re.search(re.escape(PARAGRAPH_BEFORE) + r"\s+(\S+?)([.!?]*)(\s+)" + re.escape(PARAGRAPH_AFTER), text)
        if not m:
            row["outcome"] = "INSTRUMENT: the paragraph anchors were not found in the delivered text"
            return row, pid, doc
    else:
        m = re.search(r"(\S+?)([.!?]*)(\s*)$", text)
    heard, punct, trail = m.group(1), m.group(2), m.group(3)
    # The word and its punctuation come from the log; the TRAILING whitespace a
    # person has to delete is whatever the host kept: Slack drops the pasted
    # trailing space, Gmail keeps it as a phantom no-break space that is not a
    # deletable character, Mail keeps it as a real one (HOST_POLICY). With no
    # matching read-back the log's own trail stands.
    try:
        trail, refusal = trailing_rule(read_back, heard, punct, trail, trailing_class)
    except d.Aborted as error:
        # Returned with the staged handle, so Mail's id-based cleanup still runs.
        row["outcome"] = f"INSTRUMENT: {error}"
        if not strict:
            row["cleanup_skipped"] = NO_KEY_CLEANUP
        return row, pid, doc
    if refusal:
        row["outcome"] = f"INSTRUMENT: {refusal} ({app})"
        if not strict:
            row["cleanup_skipped"] = NO_KEY_CLEANUP
        return row, pid, doc
    if strict and not (read_back and read_back.endswith(heard + punct + trail)):
        # The log never authorizes a strict edit: the host must show the suffix.
        row["outcome"] = "INSTRUMENT: host text does not confirm the delivered suffix"
        return row, pid, doc
    row["heard"] = heard
    skipped = re.search(r"learn_skipped reason=(\w+)", d.log_since(mark))
    if skipped:
        row["outcome"] = f"not_watched: learn_skipped reason={skipped.group(1)}"
        return row, pid, doc
    if heard.lower() == CORRECT.lower():
        row["outcome"] = "already_right"
        return row, pid, doc
    # The fix, typed: backspace over "<heard><punct><trail>", type "<Saurabh><punct><trail>".
    fix_mark = d.log_mark()
    activate_app(pid)
    if not wait_frontmost(bundle):
        raise d.Aborted(f"{app}: lost frontmost before the fix")
    if app == "excel":
        press("u", bundle, ctrl=True)  # enter cell edit mode with the caret at the end (Excel for Mac)
        time.sleep(0.4)  # settle: the cell switches to edit mode; no ack
    if args.paragraph:
        # Caret right after "<heard><punct>" as the HOST holds the text (its
        # read-back), then the same backspace-and-type a person does; the
        # trailing space between the sentences is left alone.
        host = focused_value(pid) or ""
        hm = re.search(re.escape(PARAGRAPH_BEFORE) + r"\s+" + re.escape(heard + punct), host)
        if not hm:
            row["outcome"] = "INSTRUMENT: the misheard word was not found in the host's text"
            return row, pid, doc
        if not place_caret(pid, len(host[: hm.end()].encode("utf-16-le")) // 2, bundle):
            row["outcome"] = "INSTRUMENT: the host refused to move the caret"
            return row, pid, doc
        trail = ""
    if strict:
        refusal, prefix = strict_edit_refusal(doc["body"], pid, heard, punct, trail)
        if refusal:
            row["outcome"] = f"INSTRUMENT: {refusal}"
            return row, pid, doc
    def on_staged_field():
        # Strict hosts: every key goes to the staged field or none does (another Mail draft
        # may take focus mid-edit).
        # The caret must also still be collapsed at the end: a moved caret or a new selection
        # inside the same body would send the next Backspace somewhere else.
        # Focus is read again after the caret: those reads take time, and focus can move
        # during them while the old body's caret still reads as at the end.
        def focused():
            return same_element(get_attr(get_ax_app(pid), "AXFocusedUIElement"), doc["body"])
        # The caret is read once more, then focus last: a caret moved, or focus taken by another
        # draft, while the reads ran is caught.
        # Known limit: focus moving to another Mail draft after that last read and before the
        # post is not caught here (CGEventPostToPid targets Mail, not one draft); the
        # strict read-back after the edit reports it.
        return not strict or (focused() and caret_at_end(doc["body"]) is True and focused()
                              and caret_at_end(doc["body"]) is True and focused())
    for _ in range(len(heard) + len(punct) + len(trail)):
        if press("backspace", bundle, guard=on_staged_field, pid=pid if strict else None) is False:
            row["outcome"] = "INSTRUMENT: focus or the caret left the end of the staged field during the edit"
            return row, pid, doc
    if args.half:
        # #3101: a retype abandoned part-way (the person stops at "Saur").
        typed = type_text(CORRECT[:4], bundle, guard=on_staged_field, pid=pid if strict else None)
    else:
        # A person types a plain space where Mail held U+00A0; the host may
        # store it as U+00A0 again, so the after-fix check treats them alike.
        typed = type_text(CORRECT + punct + trail.replace(" ", " "), bundle, guard=on_staged_field,
                          pid=pid if strict else None)
    if not typed:
        row["outcome"] = "INSTRUMENT: focus or the caret left the end of the staged field during the edit"
        return row, pid, doc
    row["typed_fix"] = True
    row["fix_done_at"] = time.time()
    row["then"], row["half"] = args.then, args.half
    # --send-fast keeps its original timing: the send must land inside the 1.5 s
    # quiet interval, so no proof screenshot or post-fix flow runs before it.
    if not args.send_fast:
        time.sleep(0.3)  # settle: the typed keys render before the proof screenshot; no ack
        row["shot_fixed"] = (
            args.screenshots and d.screenshot(f"{tag}-2-fixed.png") and f"{tag}-2-fixed.png"
        )
        after_fix = field_text(doc["body"])[0] if strict else focused_value(pid)
        row["field_after_fix"] = after_fix[-200:] if after_fix is not None else None
        if strict and not fix_landed(after_fix, CORRECT + punct + trail, prefix):
            row["outcome"] = "INSTRUMENT: the fix did not land at the end of the staged field"
            return row, pid, doc
        time.sleep(0.8)  # settle: past flushMinQuietMs (500 ms), like a person finishing the word before moving on
        if args.then == "newchat":
            # #3368 negative control: the person leaves for a new chat instead of sending (Codex only).
            window = get_attr(get_ax_app(pid), "AXFocusedWindow")
            button = find_element(window, role="AXButton", title="New chat", max_depth=30) if window is not None else None
            if button is None:
                row["outcome"] = "INSTRUMENT: no New chat button"
                return row, pid, doc
            click_into(button, "codex New chat button", bundle)
            row["then_at"] = time.time()
        elif args.then == "send":
            # #3368: the person fixes the word and sends at once (Codex only; main() refuses others).
            press("return", bundle)
            remember_codex_chat(pid)
            row["then_at"] = time.time()
        elif args.then == "switch":
            # #3101: the person moves on to another app with the caret still at the word.
            osa('tell application "Finder" to activate')
            row["switched"] = bool(d.wait_for("Finder frontmost", lambda: frontmost_bundle() == "com.apple.finder", deadline=4.0))
            row["then_at"] = time.time()
        elif args.then == "axcaret":
            # #3101: caret moved to the start by accessibility (not a person's click).
            if not place_caret(pid, 0, bundle):
                row["outcome"] = "INSTRUMENT: the host refused to move the caret"
                return row, pid, doc
            row["then_at"] = time.time()
        elif args.then == "mouseclick":
            # #3101: a real click near the field's top-left corner, as a person clicks elsewhere in the text.
            focused = get_attr(get_ax_app(pid), "AXFocusedUIElement")
            frame = element_frame(focused) if focused is not None else None
            if not frame:
                row["outcome"] = "INSTRUMENT: no frame for the focused field"
                return row, pid, doc
            require_frontmost(bundle)
            si.click(frame["x"] + 6, frame["y"] + 8)
            row["then_at"] = time.time()
        elif args.then == "continue":
            # #3101: the person goes to the end of the text and keeps typing.
            press("down", bundle, cmd=True)
            type_text(" Thanks again", bundle)
            row["then_at"] = time.time()
        elif args.then == "nextdictation":
            # #3101: the person dictates again into the same field (a send-shaped end).
            with contextlib.redirect_stdout(io.StringIO()):
                again_ok = w.test_recording(audio=clip, expect=EXPECT, timeout=45.0)
            if not again_ok:
                row["outcome"] = f"INSTRUMENT: the second recording check failed (expected {EXPECT!r} in the delivered text)"
                return row, pid, doc
            row["then_at"] = time.time()
        time.sleep(0.5)  # settle: the post-fix action renders before its proof screenshot; no ack
        row["shot_then"] = (
            args.screenshots and d.screenshot(f"{tag}-3-then.png") and f"{tag}-3-then.png"
        )
    if args.paragraph:
        time.sleep(0.5)  # settle: the host applies the keystrokes; no ack
        after = focused_value(pid) or ""
        row["fixed_ax"] = after[:400]
        if not re.search(re.escape(PARAGRAPH_BEFORE) + r"\s+" + re.escape(CORRECT + punct) + r"\s+" + re.escape(PARAGRAPH_AFTER), after):
            row["outcome"] = "INSTRUMENT: the fix did not land at the anchor"
            return row, pid, doc
    if args.send_fast:
        # The chat-app path: the person fixes the word and sends at once, well
        # inside the 1.5 s quiet interval. Return is never pressed here; the
        # box is emptied the way a send empties it (select all, delete), which
        # ends the watch with `textbox_emptied` and must flush the unjudged fix.
        time.sleep(args.send_fast / 1000.0)  # settle: the founder-chosen gap between the last keystroke and the send
        require_frontmost(bundle)
        if args.then == "send":
            # #3368: a real send (Codex only), inside the quiet interval.
            press("return", bundle)
            remember_codex_chat(pid)
        else:
            press("a", bundle, cmd=True)
            press("backspace", bundle)
        row["sent_after_ms"] = args.send_fast
    # 16 s: the caret cap (10 s from the first deferral, which follows the 1.5 s quiet interval) must fit.
    judged = d.wait_for("learn_judged", lambda: re.search(r"learn_judged arm=\w+ outcome=\w+ candidates=\d+ accepted=\d+", d.log_since(fix_mark)), deadline=16.0)
    if not judged:
        # The capture grace can end in a skip AFTER the fix was typed; read it
        # again here rather than report it as "not judged".
        skipped = re.search(r"learn_skipped reason=(\w+)", d.log_since(mark))
        if skipped:
            row["outcome"] = f"not_watched: learn_skipped reason={skipped.group(1)}"
            return row, pid, doc
        ended = d.wait_for("observation end", lambda: re.search(r"learn_observation_ended reason=\w+ settled_bursts=\d+ app_class=\w+", d.log_since(mark)), deadline=8.0)
        row["outcome"] = "not_judged: " + (ended.group(0) if ended else "no observation end within 8 s (watch still open or capture never started)")
        row["learn_lines"] = [l.split("[LearnFromEdits]")[1].strip()[:160] for l in w.log_entries_since(mark) if "[LearnFromEdits]" in l]
        return row, pid, doc
    row["judged"] = judged.group(0)
    verdict = d.parse_judged(judged.group(0))
    if verdict["outcome"] != "verdict":
        row["outcome"] = f"judge_bypassed: {verdict['outcome']}"
        return row, pid, doc
    if verdict["accepted"] == 0:
        # #3101: a correction held on weak evidence can be saved later by a strong
        # settle with no second judge row; the save line, not the first verdict, decides.
        later = d.wait_for("a later save", lambda: re.search(r"learn_added state=(\w+)", d.log_since(fix_mark)), deadline=3.0)
        row["outcome"] = "learned_after_hold" if later else "judge_refused"
        return row, pid, doc
    # The save is immediate: `learn_added` is the proof it landed (emitted only
    # after the app's own post-write reread), `learn_save_failed` a terminal
    # refusal with its reason. The pair the aligner sent is read from the
    # Debug `judged` line so the landed check follows it.
    added = d.wait_for("learn_added", lambda: re.search(r"learn_added state=(\w+)", d.log_since(fix_mark)), deadline=8.0)
    if not added:
        failed = re.search(r"learn_save_failed reason=(\w+)", d.log_since(fix_mark))
        row["outcome"] = f"save_failed: {failed.group(1)}" if failed else "judged_accepted_but_no_learn_added"
        return row, pid, doc
    row["added_state"] = added.group(1)
    pair = d.parse_judged_pair(fix_mark) or (heard, CORRECT)
    row["judged_pair"] = list(pair)
    landed = d.wait_for("the alias in custom-words.json", lambda: (lambda entry: bool(entry) and pair[0].lower() in [a.lower() for a in (entry.get("aliases") or [])])(d.word_named(pair[1])), deadline=5.0)
    # The pill is recorded, never pressed: this drill asks whether the app can
    # SEE and SAVE a fix in each app, not whether Undo works (the main drill).
    shown = d.wait_for("learn_undo_shown", lambda: d.has(fix_mark, "learn_undo_shown"), deadline=3.0)
    row["undo_shown"] = bool(shown)
    if shown and args.screenshots:
        d.screenshot(f"pill-{app}.png")
    ended = re.search(r"learn_observation_ended reason=\w+ settled_bursts=\d+ app_class=\w+", d.log_since(mark))
    row["observation"] = ended.group(0) if ended else None
    row["outcome"] = "learned" if landed else f"added_but_not_in_file: state={added.group(1)}"
    return row, pid, doc


@contextlib.contextmanager
def words_lock():
    # Keep the same lock file across runs; removing it could give each process a different lock.
    os.makedirs(d.SUPPORT, mode=0o700, exist_ok=True)
    lock = os.open(d.WORDS + ".learn-uat.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise d.Aborted("another Learn apps drill or word restore holds the lock") from error
        yield
    finally:
        os.close(lock)


def save_words_backup(path):
    snap = d.file_snapshot(d.WORDS)
    record = None
    if snap["exists"]:
        record = {"mode": snap["mode"], "bytes": base64.b64encode(snap["bytes"]).decode("ascii")}
    with tempfile.NamedTemporaryFile(mode="w", dir=os.path.dirname(path),
                                     prefix=".learn-uat-", delete=False) as backup:
        try:
            json.dump(record, backup)
            backup.flush()
            os.fsync(backup.fileno())
            os.replace(backup.name, path)
        finally:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(backup.name)
    return snap


def restore_words(path):
    if d.running_instances():
        raise d.Aborted("quit EnviousWispr before restoring the word list")
    try:
        with open(path, encoding="utf-8") as backup:
            record = json.load(backup)
        snap = {"exists": False}
        if record is not None:
            if (not isinstance(record, dict) or set(record) != {"mode", "bytes"}
                    or type(record["mode"]) is not int or not 0 <= record["mode"] <= 0o777
                    or not isinstance(record["bytes"], str)):
                raise ValueError("invalid backup shape")
            data = base64.b64decode(record["bytes"], validate=True)
            try:
                parsed = json.loads(data.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                parsed = None
            snap = {"exists": True, "mode": record["mode"], "bytes": data,
                    "sha256": hashlib.sha256(data).hexdigest(), "parsed": parsed}
    except FileNotFoundError as error:
        raise d.Aborted(f"no pending word-list backup at {path}") from error
    except (OSError, ValueError) as error:
        raise d.Aborted(f"could not read the word-list backup at {path}") from error

    try:
        d.file_restore(d.WORDS, snap)
        ok, reason = d.verify_restore(d.WORDS, snap, "words", verify_mode=True)
        if not ok:
            print(f"FAIL  word-list restore :: {reason}; backup at {path}")
            return 3
        os.unlink(path)
    except OSError as error:
        print(f"FAIL  word-list restore :: {error}; backup path is {path}")
        return 3
    print(f"PASS  word-list restore :: {reason}")
    return 0


class _StubAX:
    """Offline stand-in for AXReader: answers from tables, (ok, value) like the real one."""

    def __init__(self, attrs, params, ends=None):
        self.attrs, self.params, self.ends = attrs, params, ends or {}

    def attr(self, element, name):
        return self.attrs.get(name, (False, None))

    def param(self, element, name, argument):
        return self.params.get(name, (False, None))

    def range_ends(self, marker_range):
        return self.ends.get(marker_range, (None, None))


def self_test():
    """Pure rows for the #3435 Slice A changes; no app, no AX. Exit 0 when all pass."""
    failures = []

    def check(name, got, want):
        if got != want:
            failures.append(f"{name}: got {got!r}, want {want!r}")

    def aborts(name, fn):
        try:
            fn()
        except d.Aborted:
            return
        failures.append(f"{name}: expected d.Aborted")

    # Closed world: every host is classified, with known values.
    check("HOST_POLICY covers APPS", set(HOST_POLICY), set(APPS))
    check("HOST_POLICY values", sorted({(t in TRAILING_CLASSES, g in GATES) for t, g in HOST_POLICY.values()}), [(True, True)])
    check("only mail is strict", sorted(a for a, (_, g) in HOST_POLICY.items() if g == "strict"), ["mail"])
    check("gmail is a placeholder", HOST_POLICY["gmail"][0], "placeholder")

    nb = " "
    base = "Please send the invoices for this month to sorab"
    # Trailing rule: placeholder strips U+00A0 (today's Gmail), deletable counts it (Mail), unmeasured refuses it.
    check("placeholder strips", trailing_rule(base + nb, "sorab", "", "", "placeholder"), ("", None))
    check("deletable counts", trailing_rule("\n" + base + nb, "sorab", "", "", "deletable"), (nb, None))
    check("unmeasured refuses", trailing_rule(base + nb, "sorab", "", "", "unmeasured"),
          (None, "trailing no-break space on an unmeasured host"))
    check("unmeasured refuses without suffix match", trailing_rule("something else" + nb, "sorab", "", " ", "unmeasured"),
          (None, "trailing no-break space on an unmeasured host"))
    check("unmeasured plain space", trailing_rule(base + " ", "sorab", "", "", "unmeasured"), (" ", None))
    check("no read-back keeps log trail", trailing_rule(None, "sorab", "", " ", "unmeasured"), (" ", None))
    check("mismatching read-back keeps log trail", trailing_rule("other text", "sorab", "", "", "placeholder"), ("", None))
    aborts("control whitespace from host", lambda: trailing_rule(base + "\t", "sorab", "", "", "deletable"))
    aborts("control whitespace from log", lambda: trailing_rule(None, "sorab", "", "\n", "placeholder"))
    aborts("log U+00A0 outside deletable", lambda: trailing_rule(None, "sorab", "", nb, "placeholder"))

    # After the fix: the whole word, never a stray letter before it.
    check("fix landed", fix_landed(base[:-5] + "Saurabh" + nb, "Saurabh" + nb), True)
    check("fix landed, space for U+00A0", fix_landed(base[:-5] + "Saurabh ", "Saurabh" + nb), True)
    check("stray letter refused", fix_landed(base[:-5] + "SSaurabh" + nb, "Saurabh" + nb), False)
    check("unread field refused", fix_landed(None, "Saurabh"), False)
    check("fix after punctuation matches the gate's prefix", fix_landed("x \u2014Saurabh" + nb, "Saurabh" + nb, "x \u2014"), True)
    check("prefix changed is refused", fix_landed("y \u2014Saurabh" + nb, "Saurabh" + nb, "x \u2014"), False)

    # Modes: Mail supports only the default suffix edit with --then stay.
    def mode(**kw):
        values = {"paragraph": False, "half": False, "send_fast": 0, "send_after": None, "then": "stay"}
        values.update(kw)
        return strict_mode_refusal(argparse.Namespace(**values))
    check("default flow allowed", mode(), None)
    check("paragraph refused", mode(paragraph=True), "--paragraph")
    check("half refused", mode(half=True), "--half")
    check("send-fast refused", mode(send_fast=300), "--send-fast")
    check("send-after refused", mode(send_after=200), "--send-after")
    for then in ("switch", "axcaret", "mouseclick", "continue", "nextdictation", "send", "newchat"):
        check(f"--then {then} refused", mode(then=then), f"--then {then}")

    # field_text: value, readable-empty web area through markers, and every unreadable shape.
    marker_ok = {"AXTextMarkerRangeForUIElement": (True, "R"), "AXStringForTextMarkerRange": (True, "\n" + base + nb)}
    check("value host", field_text(None, _StubAX({"AXValue": (True, "typed")}, {})), ("typed", "value"))
    check("web area via markers", field_text(None, _StubAX({"AXValue": (True, ""), "AXRole": (True, "AXWebArea")}, marker_ok)),
          ("\n" + base + nb, "markers"))
    check("readable empty web area", field_text(None, _StubAX({"AXValue": (True, ""), "AXRole": (True, "AXWebArea")},
          {**marker_ok, "AXStringForTextMarkerRange": (True, "")})), ("", "markers"))
    check("empty non-web field", field_text(None, _StubAX({"AXValue": (True, ""), "AXRole": (True, "AXTextArea")}, {})), ("", "value"))
    check("failed value read", field_text(None, _StubAX({"AXValue": (False, None)}, {})), (None, "unreadable"))
    check("failed role read", field_text(None, _StubAX({"AXValue": (True, ""), "AXRole": (False, None)}, {})),
          (None, "unreadable"))
    check("non-string value", field_text(None, _StubAX({"AXValue": (True, 3)}, {})), (None, "unreadable"))
    check("failed marker range", field_text(None, _StubAX({"AXValue": (True, ""), "AXRole": (True, "AXWebArea")}, {})),
          (None, "unreadable"))
    check("failed marker string", field_text(None, _StubAX({"AXValue": (True, ""), "AXRole": (True, "AXWebArea")},
          {"AXTextMarkerRangeForUIElement": (True, "R")})), (None, "unreadable"))

    # caret_at_end: collapsed at the end; one left; a selection; unreadable.
    def caret(sel_start, sel_end, last=50, selected=True):
        indexes = {"s": sel_start, "e": sel_end, "last": last}

        class Indexed(_StubAX):
            def param(self, element, name, argument):
                if name == "AXIndexForTextMarker":
                    return (argument in indexes and indexes[argument] is not None), indexes.get(argument)
                return super().param(element, name, argument)
        stub = Indexed({"AXSelectedTextMarkerRange": (selected, "SEL" if selected else None)},
                       {"AXTextMarkerRangeForUIElement": (True, "R")},
                       {"SEL": ("s", "e"), "R": ("first", "last")})
        return caret_at_end(None, stub)
    check("caret at end", caret(50, 50), True)
    check("caret one left", caret(49, 49), False)
    check("selection, not a caret", caret(40, 50), False)
    check("caret unreadable", caret(None, None), None)
    check("no selection", caret(50, 50, selected=False), None)

    # Only this run's draft: an older draft with the old shared subject is never matched.
    subject = MAIL_SUBJECT.format(token="abc123")
    check("subject carries the token", "abc123" in subject and subject != "EnviousWispr learn-from-edits check (discard me)", True)
    check("no draft of ours, nothing to discard", discard_mail_drafts() if LAST_MAIL_ID is None else True, True)

    from unittest import mock
    g = sys.modules[__name__]

    # The edit gate refuses a delivered word joined to earlier text ("asorab"), before any key.
    with mock.patch.object(g, "same_element", return_value=True), \
            mock.patch.object(g, "get_ax_app", return_value=None), \
            mock.patch.object(g, "get_attr", return_value=None), \
            mock.patch.object(g, "caret_at_end", return_value=True):
        for label, body, want in (("joined word", "please asorab\xa0", "the delivered word is joined to earlier text"),
                                  ("whole word", "please sorab\xa0", None),
                                  ("word at the start", "sorab\xa0", None)):
            with mock.patch.object(g, "field_text", return_value=(body, "markers")):
                check(f"edit gate: {label}", strict_edit_refusal(None, 1, "sorab", "", "\xa0")[0], want)

    # Mail cleanup: an unreadable window list or title is never "no draft left".
    def windows(table):
        return lambda element, name: table.get((element, name))
    subject = MAIL_SUBJECT.format(token="t1")
    for label, table, want in (
            ("no window list", {}, None),
            ("an untitled window", {("app", "AXWindows"): ["w1"]}, None),
            ("only other windows", {("app", "AXWindows"): ["w1"], ("w1", "AXTitle"): "Inbox"}, []),
            ("this run's draft", {("app", "AXWindows"): ["w1", "w2"], ("w1", "AXTitle"): "Inbox",
                                  ("w2", "AXTitle"): subject}, ["w2"])):
        with mock.patch.object(g, "get_attr", windows(table)):
            check(f"compose windows: {label}", mail_compose_windows("app", subject), want)
    # Mail cleanup closes by Mail's id only, and only "no open message with that id" is closed.
    class Mail:
        def __init__(self, closes=True, readable=True):
            self.open, self.closes, self.readable, self.scripts = {6}, closes, readable, []

        def __call__(self, script):
            self.scripts.append(script)
            if script.startswith('tell application "Mail" to close') and self.closes:
                self.open.discard(int(script.split("id is ")[1].split(")")[0]))
            if script.startswith('tell application "Mail" to count'):
                if not self.readable:
                    return subprocess.CompletedProcess(script, 1, "", "error")
                n = int(script.split("id is ")[1].split(")")[0])
                return subprocess.CompletedProcess(script, 0, f"{int(n in self.open)}\n", "")
            return subprocess.CompletedProcess(script, 0, "", "")
    for label, mail, want in (("closed by its id", Mail(), True),
                              ("still open (renamed or refused)", Mail(closes=False), False),
                              ("Mail cannot say", Mail(readable=False), False)):
        with mock.patch.object(g, "mail_osa", mail), mock.patch.object(g.time, "sleep"), \
                mock.patch.object(g, "MAIL_CLEANUP_DEADLINE", 0.05):
            got = discard_mail_drafts(message_id=6)
        named = all("whose id is 6" in s for s in mail.scripts)
        check(f"discard: {label}", (got, named), (want, True))

    # The delivered text survives a multi-line polish entry, read through the real log reader.
    import datetime
    import tempfile
    stamp = "[2026-12-11T16:52:57-06:00] [INFO] [CorrectionDebug] "
    with tempfile.TemporaryDirectory(prefix="ew-apps-log-") as folder:
        path = os.path.join(folder, "app.log")
        with open(path, "w") as fh:
            fh.write(stamp + "CORRECTION_DEBUG [RAW ASR] please send it to sorab\n"
                     + stamp + "CORRECTION_DEBUG [LLM Polish] OUT: Please send it.\n\nThanks, Sorab\n"
                     + stamp + "CURSOR_REPAIR applied trailing_space\n")
        start = datetime.datetime.fromisoformat("2026-12-11T16:52:00-06:00")
        with mock.patch.object(w, "log_entries_since", lambda mark: app_log.log_entries_since(path, mark)):
            check("multi-line polish is read whole", final_text_from_log(start), "Please send it.\n\nThanks, Sorab ")

    # A dictated continuation line that quotes a marker stays text.
    with tempfile.TemporaryDirectory(prefix="ew-apps-log-") as folder:
        path = os.path.join(folder, "app.log")
        with open(path, "w") as fh:
            fh.write(stamp + "CORRECTION_DEBUG [LLM Polish] OUT: Notes:\n"
                     + "CORRECTION_DEBUG [x] OUT: quoted\nCURSOR_REPAIR trailing_space\n")
        with mock.patch.object(w, "log_entries_since", lambda mark: app_log.log_entries_since(path, mark)):
            check("a quoted marker in dictated text is not a log event", final_text_from_log(start),
                  "Notes:\nCORRECTION_DEBUG [x] OUT: quoted\nCURSOR_REPAIR trailing_space")

    # An empty title beside no exact match is not "no draft left".
    with mock.patch.object(g, "get_attr", windows({("app", "AXWindows"): ["w1"], ("w1", "AXTitle"): ""})):
        check("compose windows: an empty title is unknown", mail_compose_windows("app", subject), None)

    # The exact draft is found even beside a window whose title cannot be read.
    with mock.patch.object(g, "get_attr", windows({("app", "AXWindows"): ["w1", "w2"], ("w2", "AXTitle"): subject})):
        check("compose windows: exact match beside an untitled window", mail_compose_windows("app", subject), ["w2"])

    # Strict keys go to Mail's process only, never through the front-app path.
    from Quartz import kCGEventFlagMaskShift
    check("capital letter key", _keycode_for("S"), (si.KEY_CODES["s"], kCGEventFlagMaskShift))
    check("space key", _keycode_for(" "), (si.KEY_CODES["space"], 0))
    check("unknown character", _keycode_for("\u00e9"), None)
    sent = []
    with mock.patch.object(g, "require_frontmost", lambda bundle: None), \
            mock.patch.object(g, "post_to_pid", lambda pid, code, flags=0: sent.append((pid, code, flags))), \
            mock.patch.object(si, "press_key", lambda *a, **k: sent.append("global")), \
            mock.patch.object(si, "type_text", lambda *a, **k: sent.append("global")):
        press("backspace", "b", guard=lambda: True, pid=42)
        type_text("Sa", "b", guard=lambda: True, pid=42)
        refused = press("backspace", "b", guard=lambda: False, pid=42)
    check("strict keys are posted to the process", sent,
          [(42, si.KEY_CODES["backspace"], 0), (42, si.KEY_CODES["s"], kCGEventFlagMaskShift), (42, si.KEY_CODES["a"], 0)])
    check("a refusing guard sends nothing", refused, False)

    # A draft whose id never came back is resolved by its unique subject, or reported unverified.
    def subject_mail(answer):
        def run(script):
            if "whose subject is" in script:
                return answer
            if "count" in script:
                return subprocess.CompletedProcess(script, 0, "0\n", "")
            return subprocess.CompletedProcess(script, 0, "", "")
        return run
    for label, answer, want in (
            ("never created", subprocess.CompletedProcess("", 0, "\n", ""), True),
            ("found by subject and closed", subprocess.CompletedProcess("", 0, "8\n", ""), True),
            ("Mail does not answer", None, False),
            ("two drafts with the subject", subprocess.CompletedProcess("", 0, "8, 9\n", ""), False)):
        with mock.patch.object(g, "mail_osa", subject_mail(answer)), mock.patch.object(g.time, "sleep"), \
                mock.patch.object(g, "LAST_MAIL_ID", None), mock.patch.object(g, "PENDING_MAIL_SUBJECT", "s1"):
            check(f"pending draft: {label}", discard_mail_drafts(), want)

    # One deadline caps every Mail call: a call after it never starts.
    ran = []
    with mock.patch.object(g, "_MAIL_DEADLINE", time.monotonic() - 1), \
            mock.patch.object(g.subprocess, "run", lambda *a, **k: ran.append(a)):
        check("no Mail call starts after the cleanup deadline", (mail_osa("x"), ran), (None, []))

    # A second Mail draft is never staged while an earlier one is unresolved (its id is the only handle).
    made = []
    with mock.patch.object(g, "discard_mail_drafts", return_value=False), \
            mock.patch.object(g, "osa", lambda script: made.append(script)), \
            mock.patch.object(g, "LAST_MAIL_ID", 9):
        try:
            stage("mail")
            refused = False
        except d.Aborted as error:
            refused = "id 9" in str(error)
    check("an unresolved draft blocks a new Mail stage, before Mail is touched", (refused, made), (True, []))

    for failure in failures:
        print(f"FAIL  {failure}")
    print(f"self-test: {'PASS' if not failures else 'FAIL'} ({len(failures)} failures)")
    return 0 if not failures else 1


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    parser = argparse.ArgumentParser()
    parser.add_argument("--self-test", action="store_true",
                        help="#3435: offline checks of the host table, trailing rule, Mail mode refusals and field reads; use alone")
    parser.add_argument("--restore-words", action="store_true",
                        help="restore a pending word-list backup after quitting EnviousWispr and stopping other Learn drills")
    parser.add_argument("--run-dir")
    parser.add_argument("--screenshots", action="store_true",
                        help="take optional full-screen pictures")
    parser.add_argument("--export", help="judge export dir for the DEBUG door; omit with --shipped-judge")
    parser.add_argument("--shipped-judge", action="store_true",
                        help="#3948: run the judge the app ships (no export door, no banner wait)")
    parser.add_argument("--paragraph", action="store_true",
                        help="dictate a three-sentence paragraph with the mishearing in the middle sentence")
    parser.add_argument("--send-fast", type=int, default=0, metavar="MS",
                        help="empty the field MS milliseconds after the fix (a send inside the settle window); 0 = wait for the settle")
    parser.add_argument("--then", choices=["stay", "switch", "axcaret", "mouseclick", "continue", "nextdictation", "send", "newchat"], default="stay",
                        help="#3101: after the fix: leave the caret (stay); activate Finder (switch); set the caret to 0 by AX (axcaret); "
                             "a real mouse click at the field's top-left (mouseclick); Cmd+Down then type more words (continue); "
                             "dictate the carrier again into the same field (nextdictation); press Return, Codex only (send); open a new chat, Codex only (newchat)")
    parser.add_argument("--send-after", type=int, default=None, metavar="MS",
                        help="#3368, codex only: press Return MS ms after the paste instead of fixing (a send)")
    parser.add_argument("--codex-thread", metavar="TITLE",
                        help="#3368, codex only: type into this existing (test) chat from the sidebar instead of a new chat")
    parser.add_argument("--half", action="store_true", help="#3101: type only the first four letters of the fix")
    parser.add_argument("--apps", default="slack,discord,whatsapp,gmail,word,excel,notes,mail,safari,vscode,ghostty,obsidian,textedit")
    parser.add_argument("--sentence", help="#3969: the carrier to dictate; its LAST word is the one fixed (default: the sorab sentence)")
    parser.add_argument("--correct", help="#3969: what the last word is fixed to (default: Saurabh), e.g. 2 for a number-formatting edit")
    parser.add_argument("--expect", help="#3969: a word the delivered text must contain (default: invoices); required when --sentence lacks it")
    args = parser.parse_args()
    if args.self_test:
        parser.error("--self-test must be used alone")
    if args.restore_words and sys.argv[1:] != ["--restore-words"]:
        parser.error("--restore-words must be used alone")
    if not args.restore_words and not args.run_dir:
        parser.error("--run-dir is required for a drill run")

    backup = d.WORDS + ".learn-uat-backup"
    try:
        with words_lock():
            if args.restore_words:
                return restore_words(backup)
            if os.path.lexists(backup):
                raise d.Aborted(f"pending word-list backup at {backup}; quit EnviousWispr and stop other Learn drills. "
                                "Run this script with --restore-words before reopening the app. "
                                "Copy the current list aside first if you changed it since the interruption.")
            # The audio hold sits inside the word lock and after --restore-words (#4312).
            with d.audio_lease("learn_from_edits_apps_uat"):
                return run(args, backup, parser)
    except OSError as error:
        raise d.Aborted(f"Learn apps drill file operation failed: {error}") from error


def run(args, backup, parser):
    global SENTENCE, CORRECT, EXPECT
    if args.sentence:
        SENTENCE = args.sentence
    if args.correct:
        CORRECT = args.correct
    if args.expect:
        EXPECT = args.expect
    custom = args.sentence or args.expect or args.correct
    if args.paragraph and (args.sentence or args.expect):
        parser.error("--paragraph uses its own text; do not combine it with --sentence or --expect")
    if custom and (args.send_after is not None or args.then in ("send", "newchat")):
        parser.error("send modes dictate their own fixed text; do not combine them with --sentence, --expect or --correct")
    if args.half and len(CORRECT) <= 4:
        parser.error("--half types the first four letters of the fix; the fix must be longer than four characters")
    if EXPECT.lower() not in [re.sub(r"^\W+|\W+$", "", word) for word in SENTENCE.lower().split()]:
        parser.error(f"the sentence does not contain the expected word {EXPECT!r}; pass --expect")
    if not args.shipped_judge and not args.export:
        parser.error("--export is required unless --shipped-judge")
    d.run_dir = os.path.abspath(args.run_dir)
    os.makedirs(d.run_dir, exist_ok=True)
    apps = [a.strip() for a in args.apps.split(",") if a.strip()]
    unknown = [a for a in apps if a not in APPS]
    if unknown:
        raise d.Aborted(f"unknown apps: {unknown}")
    refused = strict_mode_refusal(args)
    if refused and all(HOST_POLICY[a][1] == "strict" for a in apps):
        # Before the route, the word list or the app change: no requested host can run this mode.
        parser.error(f"{refused} is not supported on {', '.join(apps)}; use the default --then stay edit")
    global CODEX_THREAD
    CODEX_THREAD = args.codex_thread
    if (args.send_after is not None or args.then in ("send", "newchat") or args.codex_thread) and set(apps) != {"codex"}:
        raise d.Aborted("--send-after and --then send send a message; allowed only with --apps codex (founder 2026-10-20)")

    if d.screen_is_locked():
        raise d.Aborted("the screen is locked; unlock it and hands off the Mac")
    others = [p for p in d.running_instances().values() if p != d.APP_BIN]
    if others:
        raise d.Aborted(f"another EnviousWispr instance is running: {others}; refusing to choose")
    initially_running = d.app_pid() is not None
    snaps = {"defaults": d.defaults_snapshot(), "launchctl": d.launchctl_get()}
    if not args.screenshots:
        print("Full-screen screenshots skipped (use --screenshots to enable).", flush=True)
    rows = []
    exit_code = 0
    route = None
    app_stopped = False
    audio_restored = True
    try:
        if d.app_pid() is None:
            # Startup can migrate the live dictionary before the first clear.
            snaps["words"] = save_words_backup(backup)
            d.launchctl_set(None if args.shipped_judge else args.export)
            d.start_app(shipped_judge=args.shipped_judge)
        route = d.audio_route()
        route.apply()
        d.stop_app()
        if "words" not in snaps:
            snaps["words"] = save_words_backup(backup)
        d.file_restore(d.WORDS, d.empty_words_like(snaps["words"]))
        d.defaults_write_bool(True)
        d.launchctl_set(None if args.shipped_judge else args.export)
        d.start_app(shipped_judge=args.shipped_judge)
        for app in apps:
            print(f"\n=== {app} ===", flush=True)
            d.park_pointer()
            pid = doc = None
            app_mark = d.log_mark()
            try:
                row, pid, doc = run_app(app, args)
            except (d.Aborted, tg.SetupFailed) as error:
                # SetupFailed: the take gate refused the recording after the draft was staged.
                row = {"app": app, "outcome": f"INSTRUMENT: {error}"}
                if app == "mail" and (LAST_MAIL_ID is not None or PENDING_MAIL_SUBJECT is not None) \
                        and not isinstance(error, tg.SetupFailed):
                    # A failure with no take in doubt: close this run's draft by its id only. After a
                    # take-gate failure the run ends, and the finalizer closes it once the app stopped.
                    if not discard_mail_drafts():
                        row["cleanup"] = "INSTRUMENT: this run's Mail draft is still open"
                if STAGED is not None and app != "mail":
                    # No keys after a failed take: focus may have moved to someone's field, where
                    # select-all and delete would erase it. Report the staged field instead.
                    row["cleanup"] = (f"INSTRUMENT: the take failed after {app} was staged; its test "
                                      "field was not cleaned and may hold test text")
                if isinstance(error, tg.SetupFailed):
                    # Any take-gate failure (a take or player not proven stopped, a real
                    # microphone, the route): stage no other app; end the run and restore, as
                    # before this row handler existed. Only this row's draft was cleaned above.
                    rows.append(row)
                    raise d.Aborted(str(error))
            # #3101: which completion path fired, whatever the outcome.
            # Up to 20 s for a natural end (switch ends at once; stay stays open until cleanup or the 60 s ceiling).
            # A row refused before staging started no observation, so it waits for none.
            if pid is not None:
                d.wait_for("observation end", lambda: "learn_observation_ended" in d.log_since(app_mark), deadline=20.0)
            raw = [l for l in w.log_entries_since(app_mark) if "[LearnFromEdits]" in l]
            lines = [l.split("[LearnFromEdits]")[1].strip() for l in raw]
            row["learn_lines"] = raw  # with timestamps, whole
            # Seconds from the last typed key to the settle and to the verdict (log stamps are whole seconds).
            def stamp(token):
                for l in raw:
                    if token in l:
                        m = re.match(r"\[(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[-+]\d\d:\d\d)\]", l)
                        if m:
                            from datetime import datetime
                            return datetime.fromisoformat(m.group(1)).timestamp()
                return None
            done = row.get("fix_done_at")
            for key, token in (("secs_to_settle", "learn_settle trigger="), ("secs_to_judged", "learn_judged "), ("secs_to_end", "learn_observation_ended")):
                t = stamp(token)
                row[key] = int(round(t - done)) if (t is not None and done) else None  # whole seconds: log stamps are coarse
            row["read_sources"] = sorted(set(re.findall(r"learn_read_changed source=(\w+)", "\n".join(lines))))
            row["read_failures"] = len(re.findall(r"learn_read_failed", "\n".join(lines)))
            cls = re.search(r"app_class=(\w+)", "\n".join(lines))
            row["app_class"] = cls.group(1) if cls else None
            unf = re.search(r"unfinished_edits=(\d+)", "\n".join(lines))
            row["unfinished_edits"] = int(unf.group(1)) if unf else None
            row["settle_triggers"] = re.findall(r"learn_settle trigger=(\w+)", "\n".join(lines))
            ended = re.search(r"learn_observation_ended reason=(\w+) settled_bursts=(\d+)", "\n".join(lines))
            row["ended"] = f"{ended.group(1)} bursts={ended.group(2)}" if ended else None
            row["judged_pairs"] = re.findall(r'judged "([^"]*)" -> "([^"]*)" verdict=(\w+)', "\n".join(lines))
            # #3101 builds add the judge score, the completion evidence and the accept result.
            row["judged_detail"] = re.findall(
                r'judged "([^"]*)" -> "([^"]*)" verdict=\w+ p=([\d.]+|nil) evidence=(\w+) accepted=(\w+)', "\n".join(lines))
            row["upgrades"] = re.findall(r"learn_settle_upgraded reason=(\w+)", "\n".join(lines))
            row["weak_released"] = re.findall(r"learn_weak_released pairs=(\d+)", "\n".join(lines))
            # The route that delivered the edit to the judge: a settle trigger, or (no settle line) the end that flushed it.
            if row["settle_triggers"]:
                row["route"] = "settle:" + row["settle_triggers"][0]
            elif row["judged_pairs"] and ended:
                row["route"] = "flush:" + ended.group(1)
            elif row["judged_pairs"]:
                row["route"] = "judged:unknown"
            else:
                row["route"] = "none"
            row["read_failure_kinds"] = re.findall(r"learn_read_failed n=\d+/\d+ kind=(\w+)", "\n".join(lines))
            row["lost_box"] = re.findall(r"learn_lost_box [^\n]*", "\n".join(lines))
            rows.append(row)
            print(f"  {row.get('outcome')}  heard={row.get('heard')!r} tier={row.get('paste_tier')} settle={row.get('settle_triggers')} t_settle={row.get('secs_to_settle')} ended={row.get('ended')} judged={row.get('judged_pairs')} detail={row.get('judged_detail')} upgrades={row.get('upgrades')}", flush=True)
            d.save("rows.json", rows)
            time.sleep(3.5)  # settle: the 3 s Undo pill leaves on its own before the cleanup keys; nothing may press it
            if pid is not None and "cleanup_skipped" in row:
                row["cleanup"] = row.pop("cleanup_skipped")
                d.save("rows.json", rows)
            elif pid is not None:
                try:
                    cleanup(app, pid, doc)
                except d.Aborted as error:
                    # Text or a draft may be left in a real app: the row says so
                    # and the run's exit code carries it; the next app still runs.
                    row["cleanup"] = f"INSTRUMENT: {error}"
                    print(f"  cleanup :: {row['cleanup']}", flush=True)
                    d.save("rows.json", rows)
            # Each app starts from the same state: the word is forgotten again.
            d.stop_app()
            d.file_restore(d.WORDS, d.empty_words_like(snaps["words"]))
            d.start_app(shipped_judge=args.shipped_judge)
    except d.Aborted as error:
        rows.append({"outcome": f"INSTRUMENT: {error}"})
        exit_code = 2
    finally:
        try:
            if route is not None:
                route.restore()
        except Exception as error:
            audio_restored = False
            print(f"    (audio restore failed: {error})")
        finally:
            if route is not None:
                route.close()
        try:
            d.stop_app()
            app_stopped = True
        except d.Aborted as error:
            print(f"    (app stop failed: {error})")
        # Every exit, including one no handler above catches (a take that could not tell, a
        # failed save, an interrupt): a Mail draft this run made and never proved closed is
        # closed by its id, only after the app is stopped (a take still running could paste into
        # it). Its own step: a failure here never skips the settings or dictionary restore.
        try:
            mail_open = LAST_MAIL_ID is not None or PENDING_MAIL_SUBJECT is not None
            mail_closed = not mail_open or (app_stopped and discard_mail_drafts())
        except BaseException as error:  # Ctrl+C here too: the dictionary and settings restore below must run
            mail_closed = False
            _quiet_print(f"  cleanup :: Mail draft close raised {error!r}")
        if not mail_closed:
            rows.append({"app": "mail", "outcome": "INSTRUMENT: this run's Mail draft is still open",
                         "cleanup": "INSTRUMENT: this run's Mail draft is still open"})
            _quiet_print("  cleanup :: this run's Mail draft is still open")
        restored, receipt = d.finish_restore(
            snaps, initially_running, app_stopped, audio_restored,
            words_restored=lambda: os.unlink(backup),
        )
        print(f"\n  {'PASS' if restored else 'FAIL'}  restore :: {receipt}")
        if not restored:
            exit_code = 3
        elif any(str(r.get("outcome", "")).startswith("INSTRUMENT") or "cleanup" in r for r in rows):
            exit_code = max(exit_code, 2)
        d.save("summary.json", {"exit_code": exit_code, "rows": rows, "restored": restored, "receipt": receipt})
    print(f"\nEXIT {exit_code}")
    return exit_code


if __name__ == "__main__":
    try:
        sys.exit(main())
    except d.Aborted as error:
        print(f"INSTRUMENT: {error}")
        sys.exit(2)
