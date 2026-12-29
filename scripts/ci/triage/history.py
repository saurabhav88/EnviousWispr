"""Only a maintainer's current close and local git ancestry can prove a fix boundary."""
from functools import lru_cache
import re
import subprocess
from urllib.parse import quote

from github_api import MAINTAINERS, PAGE, REPO, api, graphql, issues, pages, connection
from policy import VERSION, version
from sentry import at

STAMP = re.compile(r"<!-- tik-close: class=fixed(?:-merged-unreleased)? fix-commit=([a-f0-9]{7,40}) ")
MERGED = re.compile(r"(?i)\b(?:merged as|merge commit) " + chr(96) + r"?([0-9a-f]{40})\b")
MARKER = re.compile(r"<!-- sentry-issue-id: (ENVIOUSWISPR-[A-Z0-9]+) -->")


def trusted(post):
    author = post.get("author") or {}
    return (post.get("authorAssociation") in MAINTAINERS or
            author.get("login") == "github-actions" and "<!-- tik:v4 " in post["body"])


LINK = re.compile(r"envious-labs-llc\.sentry\.io/issues/(ENVIOUSWISPR-[A-Z0-9]+)\b")
HELD = re.compile(r"<!-- agent:sentry-triage v=\d+ fingerprint=(ENVIOUSWISPR-[A-Z0-9]+) decision=held ")


def index():
    # #5419 was filed by a person and has no sentry-triage label. Include
    # held siblings and exact links. Never infer defect identity from prose.
    by_group = {}
    visited = set()
    for label in ("sentry-triage", "tik-held-prefixtail", "tik-needs-review"):
        for case in issues(label):
            n = case["number"]
            if n in visited or n in (4604, 5306) or not trusted(case):
                continue
            visited.add(n)
            groups = set(MARKER.findall(case["body"]) or LINK.findall(case["body"]))
            for c in case["comments"]:
                if trusted(c):
                    groups.update(HELD.findall(c["body"]))
            for group in groups:
                by_group.setdefault(group, []).append(case)
    return by_group


def unlabelled(groups):
    # Before a new filing, check other issues including unlabelled reports.
    # A mention only diverts it to review, never to a hold.
    if not groups:
        return set()

    def fetch(cursor):
        return graphql('issues(first:100,after:$cursor){' + PAGE +
                       ' nodes{number title body authorAssociation author{login}}}', cursor=cursor)["issues"]

    seen = set()
    for issue in connection({"issues": fetch(None)}, "issues", fetch):
        if issue["number"] not in (4604, 5306) and trusted(issue):
            seen.update(re.findall(r"\bENVIOUSWISPR-[A-Z0-9]+\b", issue["title"] + " " + issue["body"]))
    return groups & seen | {g for g in groups - seen if discussed(g)}


def discussed(group):
    """A maintainer names the group in a comment on an open issue, as #1780 did."""
    query = quote(f'repo:{REPO} is:issue is:open in:comments "{group}"')
    found = api(f"search/issues?q={query}&per_page=100")
    if found["incomplete_results"]:
        raise RuntimeError("Incomplete GitHub response")
    # Search is fuzzy, so read the comments for the exact key.
    exact = re.compile(rf"\b{group}\b")
    return any(c["author_association"] in MAINTAINERS and exact.search(c["body"] or "")
               for i in found["items"] if i["number"] not in (4604, 5306)
               for c in pages(f"issues/{i['number']}/comments?per_page=100"))


def nonbug(case):
    stamps = [m[1] for c in case["comments"] if trusted(c)
              and (at(c["createdAt"]) - at(case["closedAt"])).total_seconds() >= -15
              for m in re.finditer(r"<!-- tik-close: class=([a-z-]+) ", c["body"])]
    return bool(stamps) and stamps[-1] in ("not-a-bug", "by-design", "telemetry-noise")


def fix_commit(case):
    if not case.get("closedAt"):
        return None
    candidates = set()
    for post in case["comments"]:
        age = (at(post["createdAt"]) - at(case["closedAt"])).total_seconds()
        if not trusted(post) or age < -15:
            continue
        stamp = STAMP.search(post["body"])
        if stamp and age >= 0:
            candidates = {stamp[1]}
        elif age <= 600:
            match = stamp or MERGED.search(post["body"])
            if match:
                candidates.add(match[1])
    if len(candidates) == 1:
        return candidates.pop()
    return None


@lru_cache(maxsize=None)
def contains(commit, ref):
    check = subprocess.run(["git", "merge-base", "--is-ancestor", commit, ref],
                           capture_output=True)
    if check.returncode not in (0, 1):
        raise RuntimeError("Could not verify release history")
    return check.returncode == 0


def boundary(commit, release, published):
    if not commit or not re.fullmatch("[0-9a-f]{7,40}", commit) or release not in published:
        return "no-fix-found"
    try:
        if not contains(commit, "HEAD"):
            return "no-fix-found"
        if contains(commit, "refs/tags/" + release):
            return "fixed-and-released"
        if any(contains(commit, "refs/tags/" + tag) for tag in published):
            return "older-than-fix"
        return "fixed-not-released"
    except RuntimeError:
        return "no-fix-found"


def releases():
    tags = sorted({r["tag_name"] for r in pages("releases?per_page=100")
                   if not r["draft"] and not r["prerelease"] and VERSION.fullmatch(r["tag_name"])},
                  key=version, reverse=True)
    if len(tags) < 2 or not all(contains("refs/tags/" + t, "HEAD") for t in tags[:2]):
        raise RuntimeError("Incomplete stable release history")
    return tags
