"""The scheduled entry point. Shadow has a read-only GitHub token."""
from datetime import timedelta
import json
import os
from pathlib import Path
import subprocess
import sys

from github_api import api, pages, REPO
import history
import policy
import report
import sentry


def stamp(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def previous_runs():
    # Ignore PR previews, skipped workflows and failed runs. A retry is not a
    # second day and cannot move the cursor past the original event time.
    runs = api(f"repos/{REPO}/actions/workflows/issue-triage.yml/runs"
               "?branch=main&status=success&per_page=100")["workflow_runs"]
    for run in runs:
        if run["event"] not in ("schedule", "workflow_dispatch"):
            continue
        jobs = api(f"repos/{REPO}/actions/runs/{run['id']}/jobs")["jobs"]
        for job in jobs:
            if job["name"] in ("shadow", "live") and job["conclusion"] == "success":
                yield job["name"], sentry.at(run["created_at"])
                break


def window(now, history_rows, mode):
    last = max((t for name, t in history_rows if name == mode and t < now), default=now)
    # One hour of overlap for delayed arrival. An outage replays the entire gap.
    start = min(last, now - timedelta(days=1)) - timedelta(hours=1)
    monday = (now - timedelta(days=now.weekday())).replace(hour=0, minute=0, second=0, microsecond=0)
    week = None
    if last < monday:
        first = (last - timedelta(days=last.weekday())).replace(hour=0, minute=0, second=0, microsecond=0)
        week = first, monday
    elif last == now and now.weekday() == 0:
        week = monday - timedelta(days=7), monday
    return start, week


def replace_section(body, content):
    begin, end = "<!-- tik:v4 begin -->", "<!-- tik:v4 end -->"
    if body.count(begin) != body.count(end) or body.count(begin) > 1:
        raise ValueError("Cannot safely update the report")
    if begin in body:
        before, block = body.split(begin)
        _, after = block.split(end)
    else:
        before, after = "", "\n\n" + body
    updated = before + begin + "\n" + content + "\n" + end + after
    if len(updated) > 65536:
        raise ValueError("Report too large")
    return updated


def write(path, **payload):
    result = subprocess.run(["gh", "api", "--method", "PATCH" if path.startswith("issues/")
                             and path.count("/") == 1 else "POST", f"repos/{REPO}/{path}",
                             "--input", "-"], input=json.dumps(payload), text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError("GitHub write failed")
    return json.loads(result.stdout)


def update_tracker(number, content):
    path = f"issues/{number}"
    issue = api(f"repos/{REPO}/{path}")
    if issue["state"] != "open" or issue["user"]["login"] != "saurabhav88":
        raise ValueError("Tracker unavailable")
    body = replace_section(issue["body"], content)
    if issue["body"] != body:
        if api(f"repos/{REPO}/{path}")["body"] != issue["body"]:
            raise RuntimeError("Tracker changed during update")
        write(path, body=body)
        if api(f"repos/{REPO}/{path}")["body"] != body:
            raise RuntimeError("Tracker verification failed")


def publish(entries, daily, weekly, date):
    update_tracker(5306, f"Daily error review, {date}\n\n" + daily)
    if weekly is not None:
        update_tracker(4604, weekly)
    for item in entries:
        group, e = item.group, item.evidence
        url = f"https://envious-labs-llc.sentry.io/issues/{group}"
        if item.decision == "new":
            labels = ["sentry-triage", "auto-triaged", "env-production", "bug",
                      "area:" + e.area, policy.priority(e)]
            line = f"{e.events} production reports on {e.release}, {e.identities} Sentry identities."
            if e.spread:
                line += (f" Over at least 14 days: {e.spread} identities on "
                         + ", ".join(tag for tag, _ in e.seen) + ".")
            created = write("issues", title=f"{e.area} {e.kind} on {e.release} ({group})",
                            labels=labels, body=f"{line}\n\n[Inspect the error]({url})\n\n"
                            f"<!-- sentry-issue-id: {group} -->\n<!-- tik:v4 created -->")
            if set(labels) - {l["name"] for l in created["labels"]}:
                raise RuntimeError("Incomplete issue labels")
        elif item.decision == "needs-reopen":
            path = f"issues/{item.issue}"
            current = api(f"repos/{REPO}/{path}")
            if current["state"] != "closed":
                continue
            marker = f"<!-- tik:v4 review {group} {current['closed_at']} -->"
            if not any(c["user"]["login"] == "github-actions[bot]" and marker in c["body"]
                       for c in pages(path + "/comments?per_page=100")):
                write(path + "/comments", body=f"{marker}\nPossible repeat on {e.release}. "
                      f"[Check the error]({url}) against the original repair before reopening. "
                      "The latest evidence is in #5306.")
            if not any(l["name"] == "tik-needs-review" for l in current["labels"]):
                write(path + "/labels", labels=["tik-needs-review"])


def build(start, now, weekly):
    cases = history.index()
    published = history.releases()
    closed = {key: max(i["closedAt"] for i in v) for key, v in cases.items()
              if all(i["closedAt"] is not None for i in v)}
    facts = list(sentry.collect(stamp(start), stamp(now), closed,
                                since=stamp(min(start, now - timedelta(days=14)))))
    entries = report.plan(facts, published, cases, lookup=history.unlabelled)
    daily, preview = report.render(entries)
    if weekly:
        low, high = map(stamp, weekly)
        rows = [(k, e) for k, e in sentry.collect(low, high, {})
                if e.kind in ("hang", "metric")]
        preview = (f"Weekly report from {low} up to but excluding {high}\n\n"
                   + report.render(report.plan(rows, published, cases))[1])
    return entries, daily, preview


def bounds(mode, now, rows, pause):
    if any(t > now for name, t in rows if name == mode):
        raise RuntimeError("A newer report already exists")
    if mode == "shadow":
        return window(now, rows, mode)
    # The legacy writer is off. Historical replay and one completed read-only
    # preview after the pause precede the first write. Audit after a live week.
    paused = sentry.at(pause)
    current = [(name, t) for name, t in rows if paused <= t < now]
    if not current:
        raise RuntimeError("Missing successful preview since the pause")
    if not any(name == "live" for name, _ in current):
        _, weekly = window(now, [("live", paused)], mode)
        return paused - timedelta(hours=25), weekly
    return window(now, current, mode)


def main():
    mode = os.environ["TIK_MODE"]
    if mode not in ("live", "shadow"):
        raise ValueError("Bad mode")
    run = api(f"repos/{REPO}/actions/runs/{int(os.environ['GITHUB_RUN_ID'])}")
    now = sentry.at(run["created_at"])
    rows = list(previous_runs())
    pause = os.environ.get("TIK_PAUSED_AT")
    start, weekly = bounds(mode, now, rows, pause)
    entries, daily, preview = build(start, now, weekly)
    result = (f"# {mode} since {stamp(start)} through {stamp(now)}\n\n{daily}\n\n"
              + ("" if weekly else "Daily freeze preview\n\n") + preview)
    Path(os.environ["GITHUB_STEP_SUMMARY"]).write_text(result + "\n")
    print(result)
    if mode == "live":
        publish(entries, daily, preview if weekly else None, now.date())


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Never interpolate exception text, URLs, payloads or raw event fields.
        print(f"Triage incomplete ({type(error).__name__}). Check access and input shape.", file=sys.stderr)
        sys.exit(1)
