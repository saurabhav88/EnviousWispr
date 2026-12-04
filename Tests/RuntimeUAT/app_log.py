"""Rotation-aware app log entries for live UAT and the standalone verdict command."""

import datetime as _dt
import os

APP_LOG_PATH = os.path.expanduser("~/Library/Logs/EnviousWispr/app.log")
LOG_SHELF = [f"app.{i}.log" for i in range(5, 0, -1)] + ["app.log"]


def _line_timestamp(line):
    """The ISO-8601 stamp `AppLogger` puts at the head of every line, or None."""
    if not line.startswith("["):
        return None
    end = line.find("]")
    if end < 0:
        return None
    try:
        return _dt.datetime.fromisoformat(line[1:end])
    except ValueError:
        return None



def _line_in_window(line, start):
    """Is this log line stamped at or after `start`?

    ONE implementation, two callers. The consolidation that gave the harness a
    single log reader briefly left this test written twice - in the reader and in
    the banner counter - and the mutation control caught it as a DUPLICATED ANCHOR
    rather than as a survivor. That is the cheaper of the two ways to find out.

    A line whose stamp will not parse answers NO. `AppLogger` writes a well-formed
    stamp on every line, so an unparseable one is a mangled line rather than an
    event, and the process SAMPLES remain the mechanism that does not depend on
    the log being readable at all.
    """
    stamp = _line_timestamp(line)
    if stamp is None:
        return False
    # FLOOR THE START TO THE SECOND. `AppLogger` writes second-resolution stamps
    # (`2026-08-25T17:55:04-04:00`, no fraction) while `datetime.now()` carries
    # microseconds, so a line written 0.4s AFTER the window opened compares as
    # BEFORE it and is discarded. Measured live: the double press fired, all three
    # markers were in the log, and the per-attempt check reported "did not register
    # after 3 attempts" - the harness driving three gestures against an app that
    # had already done what was asked.
    #
    # Direction is the expensive one and it is why a unit-covered change still
    # needed a live run: it fails toward NOT SEEING evidence. For the banner scan
    # that is permissive (a launch goes uncounted); for the marker check it is a
    # false product failure; and for the retry it is the saboteur case this file
    # already documents, since an unseen marker is what licenses the next press.
    # A window a fraction of a second wide is exactly where it bites, which is the
    # per-attempt check and nowhere else - the ones with a start seconds earlier
    # were unaffected, so nothing failed until the window got small.
    return stamp >= start.replace(microsecond=0)



def _entries_from_texts(named_texts, start):
    """The pure half of `log_entries_since`: [(fileid, name, index, [lines])] for
    every ENTRY whose stamped first line is at or after `start`.

    An entry is one stamped line plus every unstamped line that follows it, in
    file order. A continuation line before any stamp belongs to an entry that
    began in an earlier file (or was truncated) and is dropped, because there is
    nothing to attach it to.

    `fileid` is the STABLE identity of the file the entry came from — its
    (device, inode) — and `index` the entry's line number within it. Merging on
    (fileid, index) survives rotation between the two sweeps: `app.log` moved to
    `app.1.log` keeps its inode, so the same entry read twice collapses, while a
    fresh `app.log` gets a new inode and is kept. `name` rides along only to order
    the output oldest-file-first; it is NEVER part of the identity, because the
    name is exactly what rotation changes. Two byte-identical entries in one file
    have different `index`, so both survive.
    """
    out = []
    for fileid, name, text in named_texts:
        current = None
        for i, line in enumerate(text.splitlines()):
            if _line_timestamp(line) is not None:
                if current is not None and _line_in_window(current[3][0], start):
                    out.append(current)
                current = (fileid, name, i, [line])
            elif current is not None:
                current[3].append(line)
        if current is not None and _line_in_window(current[3][0], start):
            out.append(current)
    return out



def _merge_entries(entries):
    """Dedup entries by (fileid, index) and flatten to lines, oldest file first.

    Extracted so the ROTATION-BETWEEN-SWEEPS case is testable without staging a
    real 10 MiB rotation: the self-test hands it two synthetic sweeps where the
    same fileid reappears under a rotated name plus a fresh fileid for the new
    file, and asserts nothing is duplicated or lost.
    """
    # Resolve each file's CURRENT name from the LATEST sweep. `entries` is
    # sweep1 + sweep2, so a later entry for the same fileid overwrites an earlier
    # one — after a rotation between sweeps, sweep1 saw the file as `app.log` and
    # sweep2 as `app.1.log`, and the shelf ORDER must use the latter. Without this,
    # a deduped entry keeps its stale `app.log` name and sorts as if it were the
    # live file, interleaving an old take's lines with the new take's (Codex diff
    # review r2).
    latest_name = {}
    for fileid, name, _index, _body in entries:
        latest_name[fileid] = name

    # Keep the LATEST body for each (fileid, index). A later sweep can hold the
    # COMPLETE multi-line block for an entry the earlier sweep read mid-write
    # (truncated); skipping the duplicate would retain the truncated first copy
    # and lose the rest of the block (cloud+local Codex review, PR #2780). A dict
    # preserves first-seen key order while overwriting the body, and a later read
    # of the same entry is always at least as complete as an earlier one.
    by_key = {}
    for fileid, _name, index, body in entries:
        by_key[(fileid, index)] = (fileid, index, body)
    merged = list(by_key.values())

    def shelf_key(fileid):
        name = latest_name.get(fileid)
        return LOG_SHELF.index(name) if name in LOG_SHELF else len(LOG_SHELF)

    merged.sort(key=lambda e: (shelf_key(e[0]), e[1]))
    lines = []
    for _fileid, _idx, body in merged:
        lines.extend(body)
    return lines



def _sweep_log_entries(log_path, start):
    """One pass over the log shelf: `_entries_from_texts` of every readable file."""
    directory = os.path.dirname(log_path)
    named = []
    for name in LOG_SHELF:
        try:
            with open(os.path.join(directory, name), "rb") as fh:
                st = os.fstat(fh.fileno())
                fileid = (st.st_dev, st.st_ino)
                named.append((fileid, name, fh.read().decode("utf-8", "replace")))
        except OSError:
            continue
    return _entries_from_texts(named, start)



def take_start(log_path, now=None):
    """(now, the entries already stamped in this second). Log stamps have one-second resolution,
    so the previous take's terminal can share the second this take starts in (#4757)."""
    now = now or _dt.datetime.now().astimezone()
    entries = _sweep_log_entries(log_path, now) + _sweep_log_entries(log_path, now)  # twice, for a rotation between
    return now, frozenset((fileid, i) for fileid, _name, i, _lines in entries)



def log_entries_since(log_path, start, skip=frozenset()):
    """Every `app.log` ENTRY stamped at or after `start`, as a flat list of lines,
    oldest first, across the rotated predecessors. THE READER FOR CONTENT.

    Differs from `log_lines_since` in exactly one way: unstamped continuation
    lines stay attached to the stamped line before them, so a multi-line polish
    block (`code-uat.md` RULE: read-a-multi-line-polish-from-the-LOG-BLOCK-not-
    the-harness-field) survives. Two sweeps are taken for the same rotation reason
    as `log_lines_since`, and merged by (device, inode, line index) so a rotation
    BETWEEN the sweeps neither duplicates an entry (the renamed file keeps its
    inode) nor loses the new one (a fresh file has a new inode). Grounded review
    r2 + diff review of #2775.
    """
    return _merge_entries([e for e in _sweep_log_entries(log_path, start) + _sweep_log_entries(log_path, start)
                           if (e[0], e[2]) not in skip])

