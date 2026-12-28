"""macOS error groups only. No free text queries, redirects or raw payload logging."""
from dataclasses import replace
import json
import os
import re
import time
from datetime import datetime
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

from policy import FREEZES, SHORT, VERSION, reduce_events

BASE = "https://us.sentry.io/api/0/organizations/envious-labs-llc/"
PROJECT = "4511097112428544"
ERRORS = "issue.category:error"


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def read(path, params):
    url = BASE + path + "?" + urlencode(params, doseq=True)
    request = Request(url, headers={"Authorization": "Bearer " + os.environ["TRIAGE_READ"]})
    for attempt in range(3):
        try:
            with build_opener(NoRedirect).open(request, timeout=30) as response:
                return json.load(response), response.headers.get("Link", "")
        except HTTPError as exc:
            if exc.code != 429 or attempt == 2:
                raise RuntimeError(f"Sentry HTTP {exc.code}") from None
            time.sleep(min(65, max(1, int(exc.headers.get("Retry-After", "30")))))


def table(data):
    """Rows of an event query, which arrive inside an object with a schema."""
    if not isinstance(data.get("data"), list) or "last_seen()" not in data["meta"]["fields"]:
        raise ValueError("Unexpected event schema")
    return data["data"]


def pages(path, rows=lambda data: data, **params):
    seen = set()
    while True:
        data, links = read(path, params)
        data = rows(data)
        if not isinstance(data, list):
            raise ValueError("Unexpected response")
        yield from data
        nxt = next((link for link in links.split(",") if 'rel="next"' in link), "")
        if not nxt or 'results="false"' in nxt:
            break
        # Never follow a response URL with the credential, just reuse its cursor.
        cursor = parse_qs(urlsplit(nxt.split("<")[1].split(">")[0]).query)["cursor"][0]
        if cursor in seen:
            raise ValueError("Repeated cursor")
        seen.add(cursor)
        params["cursor"] = cursor


def preflight():
    data, _ = read("events/", dict(project=PROJECT, query=ERRORS, statsPeriod="24h",
                                   field=["issue", "count()"], dataset="errors"))
    if not isinstance(data.get("data"), list) or "count()" not in data["meta"]["fields"]:
        raise ValueError("Unexpected event schema")


def groups(start, end):
    for item in pages("issues/", project=PROJECT, query=ERRORS + " is:unresolved",
                      start=start, end=end, per_page=100):
        verify_group(item)
        yield item


def verify_group(item):
    if not (item.get("issueCategory") == "error" and str(item["project"]["id"]) == PROJECT
            and SHORT.fullmatch(item["shortId"]) and re.fullmatch("[0-9]+", item["id"])):
        raise ValueError("Wrong Sentry group")


def at(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def events(item, start, end):
    # This is a direct read of a verified error group. Adding a group search
    # expression to the event-detail endpoint returned zero for a known hit.
    verify_group(item)
    seen = set()
    for e in pages("issues/" + item["id"] + "/events/", full="true", start=start, end=end, per_page=100):
        if str(e["groupID"]) != item["id"] or str(e["projectID"]) != PROJECT:
            raise ValueError("Unexpected event scope")
        if e["eventID"] not in seen and at(start) <= at(e["dateCreated"]) < at(end):
            seen.add(e["eventID"])
            yield e


def spread(item, start, end):
    """Count identities over a longer time. Return numbers only, never an identity.

    As in events(), the group is verified here because a search that names both the
    group and its category returns nothing."""
    verify_group(item)
    data = list(pages(
        "events/", rows=table, project=PROJECT, dataset="errors", start=start, end=end, per_page=100,
        query=f"issue:{item['shortId']} environment:production !app.build_type:debug !synthetic:true",
        field=["release", "user", "last_seen()"], sort="-last_seen()"))
    if not data:
        raise ValueError("Missing history for active group")
    found = {}
    for r in data:
        tag = "v" + (r["release"] or "").removeprefix("com.enviouswispr.app@")
        if VERSION.fullmatch(tag):
            # A report without an identity still shows that this version has the fault.
            found.setdefault(tag, set()).update([r["user"]] if r["user"] else [])
    return len(set().union(*found.values())), tuple(sorted((t, len(u)) for t, u in found.items()))


def collect(start, end, closed, since=None):
    preflight()
    for item in groups(start, end):
        # Exclude activity before the current close, even during a catch-up run.
        low = max(start, closed.get(item["shortId"], start))
        if low >= end:
            continue
        facts = list(reduce_events(events(item, low, end)))
        if not facts and at(low) < at(item["lastSeen"]) < at(end):
            raise ValueError("Missing events for active group")
        if since and any(f.kind == "crash" or f.kind in FREEZES and f.stack == "app" for f in facts):
            people, seen = spread(item, max(since, closed.get(item["shortId"], since)), end)
            facts = [replace(f, spread=people, seen=seen) if f.kind in ("crash", *FREEZES) else f
                     for f in facts]
        for fact in facts:
            yield item["shortId"], fact
