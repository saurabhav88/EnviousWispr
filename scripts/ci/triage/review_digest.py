"""TOK trial. Read-only, cumulative and keyed by the original review comment."""
import hashlib
import os
import re
import subprocess
from datetime import datetime, timedelta, timezone
from pathlib import Path

from github_api import MAINTAINERS, PAGE, connection, graphql, issues

BOT = "chatgpt-codex-connector"
SOURCE = re.compile(r"(?m)^<!-- codex-source: pr=(\d+), review=(\d+)(?:, (?:comment=(\d+)|body_hash=([0-9a-f]{16}|n/a)))? -->\s*$")
COMMENT = "url body author{login} authorAssociation createdAt"
THREAD = "id isResolved isOutdated path comments(first:15){" + PAGE + " nodes{" + COMMENT + " pullRequestReview{url}}}"
FIELDS = "number mergedAt updatedAt body mergeCommit{oid}"
CHILDREN = {"reviewThreads": THREAD, "comments": COMMENT,
            "reviews": "url body author{login} state submittedAt"}


def child_fields():
    return " ".join(f"{k}(first:20){{{PAGE} nodes{{{fields}}}}}" for k, fields in CHILDREN.items())


def merged_since(start):
    def fetch(cursor):
        return graphql('pullRequests(states:MERGED,baseRefName:"main",first:25,after:$cursor,'
                       'orderBy:{field:UPDATED_AT,direction:DESC}){' + PAGE + ' nodes{' + FIELDS
                       + ' ' + child_fields() + '}}', cursor=cursor)["pullRequests"]

    for pr in connection({"pullRequests": fetch(None)}, "pullRequests", fetch):
        if pr["updatedAt"] < start:
            break
        if pr["mergedAt"] >= start:
            yield pr


def expand(pr):
    for name, fields in CHILDREN.items():
        def fetch(cursor):
            return graphql("pullRequest(number:$number){" + name + "(first:50,after:$cursor){"
                           + PAGE + " nodes{" + fields + "}}}", number=pr["number"],
                           cursor=cursor)["pullRequest"][name]
        pr[name] = list(connection(pr, name, fetch))
    for thread in pr["reviewThreads"]:
        def replies(cursor):
            # node is a top-level field, so use a separate bounded query for long threads.
            from github_api import api
            result = api("graphql", "-f", "id=" + thread["id"], "-f", "cursor=" + cursor,
                         "-f", "query=query($id:ID!,$cursor:String!){node(id:$id){"
                         "... on PullRequestReviewThread{comments(first:100,after:$cursor){"
                         + PAGE + " nodes{" + COMMENT + "}}}}}")
            return result["data"]["node"]["comments"]
        thread["comments"] = list(connection(thread, "comments", replies))
    return pr


def tracked_findings():
    for label in ("codex-review", "sentry-triage"):
        for issue in issues(label):
            for post in [issue, *issue["comments"]]:
                if post["authorAssociation"] in MAINTAINERS:
                    for pr, review, cid, digest in SOURCE.findall(post["body"] or ""):
                        yield (int(pr), int(review), cid or digest or "*"), issue["number"]


def bot(post):
    return (post.get("author") or {}).get("login") == BOT


def review_id(post):
    return int(post["url"].split("#pullrequestreview-")[-1])


def review_text(body):
    # Remove the connector's stock header/footer, not arbitrary text that
    # follows a receipt. A receipt can be on a review that also has findings.
    text = re.sub(r"(?s)<details>\s*<summary>[^<]*About Codex in GitHub.*?</details>", "", body)
    text = re.sub(r"(?m)^(?:<!-- codex-review-receipt:v1 -->|### 💡 Codex Review|"
                  r"Here are some automated review suggestions for this pull request\.|"
                  r"\*\*Reviewed commit:\*\* .*|Codex Review: Didn't find any major issues.*)$", "", text)
    text = re.sub(r"<!-- codex-review-turn:[a-f0-9]+:findings -->", "", text)
    return " ".join(text.split())


def assess(pr, tracked, changed_since):
    """A receipt, unrelated caveat, or later edit alone cannot resolve a finding."""
    limits = re.search(r"^## Known limits\s*$(.*?)(?=^## |\Z)", pr["body"] or "", re.M | re.S)
    inline = set()
    for thread in pr["reviewThreads"]:
        first, *rest = thread["comments"]
        if not bot(first):
            continue
        cid = int(first["url"].split("#discussion_r")[-1])
        replies = [x for x in rest if x["authorAssociation"] in MAINTAINERS]
        rid = review_id(first["pullRequestReview"])
        scope = (pr["number"], rid)
        inline.add((rid, review_text(first["body"])))
        if thread["isResolved"]:
            status = "resolved"
        elif (*scope, str(cid)) in tracked or (*scope, "*") in tracked:
            status = "tracked"
        else:
            status = "review"
        notes = []
        if replies:
            notes.append("maintainer replied")
        if limits and limits[1].strip():
            notes.append("known limits recorded")
        if thread["isOutdated"]:
            notes.append("line moved")
        if status == "review" and changed_since(pr["mergeCommit"]["oid"], thread["path"]):
            notes.append("file changed after merge")
        yield f"discussion_r{cid}", status, notes

    for review in pr["reviews"]:
        if not bot(review) or review["state"] in ("DISMISSED", "PENDING"):
            continue
        rid = review_id(review)
        body = review["body"].strip()
        text = review_text(body)
        if not text or (rid, text) in inline or text.lower() in ("lgtm", "looks good", "approved"):
            continue
        digest = hashlib.sha256(body.encode()).hexdigest()[:16]
        covered = any((pr["number"], rid, key) in tracked for key in (digest, "*"))
        yield f"pullrequestreview-{rid}", "tracked" if covered else "review", ["review body"]


def changed_since(sha, path):
    return bool(subprocess.check_output(
        ["git", "--literal-pathspecs", "log", "-1", "--format=%H", sha + "..HEAD", "--", path]))


def report(start):
    counts = dict(merged=0, receipts=0, formal=0, resolved=0, tracked=0, review=0)
    found = []
    tracked = None
    for pr in merged_since(start):
        expand(pr)
        counts["merged"] += 1
        counts["receipts"] += sum(bot(c) and "codex-review-receipt:v1" in c["body"]
                                  for c in pr["comments"])
        counts["formal"] += sum(bot(c) for c in pr["reviews"])
        if (pr["reviews"] or pr["reviewThreads"]) and tracked is None:
            tracked = dict(tracked_findings())
        for anchor, status, notes in assess(pr, tracked, changed_since):
            counts[status] += 1
            if status == "review":
                n = int(pr["number"])
                url = f"https://github.com/saurabhav88/EnviousWispr/pull/{n}#{anchor}"
                found.append(f"- [PR #{n}, {anchor}]({url}) " + ", ".join(notes))
    return "\n".join(["## Review follow-up since " + start[:10],
                      " · ".join(f"{v} {k}" for k, v in counts.items()),
                      "Unresolved candidates need a human check before counting a missed bug.",
                      *found])


if __name__ == "__main__":
    start = datetime.strptime(os.environ["TRIAL_START"], "%Y-%m-%d").replace(tzinfo=timezone.utc)
    now = datetime.now(timezone.utc)
    if start <= now < start + timedelta(days=30):
        summary = report(start.strftime("%Y-%m-%dT00:00:00Z"))
    else:
        summary = "Outside the 30-day review trial. No review data fetched."
    print(summary)
    if "GITHUB_STEP_SUMMARY" in os.environ:
        Path(os.environ["GITHUB_STEP_SUMMARY"]).write_text(summary + "\n")
