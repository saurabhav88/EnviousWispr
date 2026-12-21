"""Pick the recipe issues with an open warning, to recheck them after a merge."""
import json
import sys

from github_api import pages

MARKER = "<!-- test-hardening-recipe-check -->"


def verdict(comments):
    return next((c for c in reversed(comments) if c["user"]["login"] == "github-actions[bot]"
                 and (c["body"] or "").startswith(MARKER)), None)


def existing(number):
    return verdict(pages(f"issues/{number}/comments?per_page=100"))


def warnings():
    for issue in pages("issues?state=open&labels=test-hardening&per_page=100"):
        if "pull_request" not in issue and issue["comments"]:
            previous = existing(issue["number"])
            if previous and "## Recipe check: not runnable" in previous["body"]:
                yield issue["number"]


if __name__ == "__main__":
    if len(sys.argv) == 2:
        print((existing(int(sys.argv[1])) or {}).get("id", ""))
    else:
        print(json.dumps(list(warnings())))
