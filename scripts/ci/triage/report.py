"""Render the same restricted, ranked report for replay, shadow and publication."""
from collections import defaultdict
from dataclasses import dataclass

from history import boundary, fix_commit, nonbug
from policy import FREEZES, SERIOUS, Evidence, decide, priority, row, table


@dataclass
class Entry:
    group: str
    evidence: Evidence
    decision: str
    issue: int | None = None
    fix: str = "no-fix-found"

    def render(self):
        text = self.decision
        if self.issue:
            text += f" #{self.issue}"
        if self.fix != "no-fix-found":
            text += f" ({self.fix})"
        if self.decision in ("new", "needs-reopen") and self.evidence.spread > self.evidence.identities:
            text += f" ({self.evidence.spread} IDs over the longer count)"
        return row(self.group, self.evidence, text)


def rank(entry):
    e = entry.evidence
    return (e.stack == "app", e.identities, e.events, entry.group)


def plan(facts, published, cases, lookup=None):
    by_key = defaultdict(list)
    for group, e in facts:
        matches = cases.get(group, [])
        opens = [i for i in matches if i["state"] == "OPEN"]
        target = (opens or matches)[0] if opens or len(matches) == 1 else None
        if matches and not target and e.kind in ("crash", *FREEZES) and e.people >= SERIOUS:
            # Several closed issues must not hide a serious repeat. Use the last one closed.
            target = max(matches, key=lambda i: i["closedAt"])
        state = target["state"].lower() if target else None
        fix = "no-fix-found"
        if state == "closed":
            found = [boundary(fix_commit(i), e.release, published) for i in [target, *matches]]
            fix = next((f for f in found if f in ("fixed-not-released", "older-than-fix")), found[0])
        action = decide(e, published[:2], prior=state, fixed=fix)
        if (action == "needs-reopen" and e.kind == "error" and nonbug(target)
                and e.release not in published[:2]):
            action = "previously declined"
        if action == "needs-reopen" and e.kind in FREEZES and nonbug(target):
            action = "weekly"
        if action == "new" and matches:
            action = "review"
        if action != "omit":
            by_key[group].append(Entry(group, e, action, target["number"] if target else None, fix))
    candidates = {key for key, rows in by_key.items() if any(i.decision == "new" for i in rows)}
    mentions = lookup(candidates) if lookup and candidates else set()
    entries = []
    new = []
    for group_rows in by_key.values():
        create = [item for item in group_rows if item.decision == "new"]
        if create and create[0].group in mentions:
            for item in create:
                item.decision = "review"
        elif create:
            best = min(create, key=lambda x: (priority(x.evidence), -x.evidence.identities))
            new.append(best)
            for item in create:
                if item is not best:
                    item.decision = "same group"
        entries.extend(group_rows)
    new.sort(key=lambda x: (priority(x.evidence), -x.evidence.people, x.group))
    for item in new[3:]:
        item.decision = "overflow review"
    return entries


def render(entries):
    weekly = [i for i in entries if i.evidence.kind in FREEZES]
    # Different reporters can describe the same stall. Keep rows separate, with
    # threshold and reporter visible, rather than manufacturing a combined count.
    freezes = ["## Freeze review", "AppHang changed from 2s to 5s in v2.6.3. MetricKit can overlap.",
               "Each row counts distinct Sentry identities on that release. Do not add rows together.",
               table([i.render() for i in sorted(weekly, key=rank, reverse=True)])]
    daily = []
    for title, actions in [("Check for a recurrence", {"needs-reopen"}),
                           ("New reports", {"new", "same group", "overflow review"}),
                           ("Needs a decision", {"review"}), ("Already covered", {"tracked", "pre-fix", "previously declined"})]:
        lines = [i.render() for i in entries if i.decision in actions]
        if lines:
            daily.extend(["## " + title, table(lines)])
    return "\n\n".join(daily) or "No daily items.", "\n\n".join(freezes)
