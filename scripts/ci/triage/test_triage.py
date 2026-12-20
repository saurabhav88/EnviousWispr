"""Historical replay plus harness and privacy controls. Never consume a network credential."""
import csv
import unittest
from collections import defaultdict
from pathlib import Path
from unittest.mock import patch

import history
import policy
import report
import sentry
import run


def evidence(kind="crash", n=1, release="v2.6.3"):
    return policy.Evidence(release, kind, n, n, "recording", "app")


class Replay(unittest.TestCase):
    def test_at_filing(self):
        expected, batches, versions = {}, defaultdict(list), {}
        with Path(__file__).with_name("replay.csv").open() as data:
            for r in csv.DictReader(data):
                key = "ENVIOUSWISPR-" + r["number"]
                self.assertEqual(expected.setdefault(key, r["expected"]), r["expected"])
                if r["kind"] == "tracker":
                    continue
                day = r["filed"][:10]
                versions[day] = [r["latest"], r["previous"]]
                batches[day].append((key, policy.Evidence(r["release"], r["kind"], int(r["events"]),
                                     int(r["identities"]), r["area"], r["stack"], r["beta"] == "1")))
        fixes = {k for k, v in expected.items() if v == "fix"}
        noise = {k for k, v in expected.items() if v == "noise"}
        self.assertEqual((len(expected), len(fixes), len(noise)), (93, 13, 77))
        shown, filed, weekly, review = set(), set(), set(), set()
        case = dict(number=4532, state="CLOSED", closedAt="2026-12-05T12:30:18Z", comments=[
            dict(authorAssociation="OWNER", createdAt="2026-12-05T12:30:18Z",
                 body="Fixed by #5247, merged as 18c0e68422dc2c2ef15e31656ef4e5fcd39a6c6c")])
        prior = {"ENVIOUSWISPR-4532": [case]}
        for day, data in batches.items():
            entries = report.plan(data, versions[day] + ["v2.6.2", "v2.5.5"], prior)
            daily, rollup = report.render(entries)
            for item in entries:
                key = item.group
                if item.decision == "new":
                    filed.add(key)
                if item.decision == "weekly":
                    self.assertIn(f"| {key} |", rollup)
                    weekly.add(key)
                    shown.add(key)
                elif item.decision in ("new", "needs-reopen", "review", "overflow review"):
                    self.assertIn(f"| {key} |", daily)
                    shown.add(key)
                    if "review" in item.decision:
                        review.add(key)
            if day == "2026-12-20":
                self.assertEqual([i.evidence.release for i in entries if i.decision == "needs-reopen"],
                                 ["v2.6.3"])
                self.assertIn("needs-reopen #4532 (fixed-and-released)", daily)
        self.assertFalse(fixes - shown)
        self.assertIn("ENVIOUSWISPR-4532", shown)
        # Give no savings credit for review work or for the disputed single-user
        # crash #5465, whose events also include the newest release on filing day.
        avoided = noise - filed - review - {"ENVIOUSWISPR-5465"}
        self.assertGreaterEqual(len(avoided), 0.8 * len(noise))
        print(f"Historical replay: {len(avoided)}/77 candidate filings avoided, "
              f"{len(fixes & filed)} direct, {len(fixes & weekly)} weekly, "
              f"{len(fixes & review)} review of 13 fixes. Separate recurrence flagged.")

    def test_burst_and_repeat(self):
        tags = ["v2.6.3", "v2.6.2"]
        cases = [(f"ENVIOUSWISPR-{n}", evidence(n=n)) for n in range(1, 6)]
        rows = report.plan(cases + cases[:1], tags, {})
        self.assertEqual([r.group for r in rows if r.decision == "new"],
                         ["ENVIOUSWISPR-3", "ENVIOUSWISPR-4", "ENVIOUSWISPR-5"])
        mentioned = report.plan(cases, tags, {}, lookup=lambda keys: {"ENVIOUSWISPR-5"})
        self.assertEqual(sum(i.decision == "new" for i in mentioned), 3)
        self.assertEqual(mentioned[-1].decision, "review")
        self.assertEqual(policy.decide(evidence(), tags, prior="closed"), "needs-reopen")
        self.assertEqual(policy.decide(evidence(), tags, prior="closed", fixed="older-than-fix"), "pre-fix")
        self.assertEqual(policy.decide(evidence(release="v2.6.1"), tags), "review")
        self.assertEqual(policy.priority(evidence()), "P2-medium")

    def test_fix_proof(self):
        sha = "18c0e68422dc2c2ef15e31656ef4e5fcd39a6c6c"
        tags = ["v2.6.3", "v2.6.2"]
        self.assertEqual(history.boundary(sha, tags[0], tags), "fixed-and-released")
        self.assertEqual(history.boundary(sha, tags[1], tags), "older-than-fix")
        self.assertEqual(history.boundary(sha, tags[1], tags[1:]), "fixed-not-released")
        self.assertEqual(history.boundary(None, tags[1], tags), "no-fix-found")

    def test_frames(self):
        for symbol in ["Never", "getCache", "main", "EnviousWisprApp.$main"]:
            self.assertIsNone(policy.frame_area(dict(inApp=True, function=symbol)))
        self.assertIsNone(policy.frame_area(dict(filename="Sources/App/EnviousWisprApp.swift")))
        self.assertEqual(policy.frame_area(dict(module="EnviousWisprAudio")), "recording")
        self.assertEqual(policy.frame_area(dict(absPath="Sources/EnviousWisprLLM/File.swift")), "polish")

    def test_retry_after_label_loss(self):
        group = "ENVIOUSWISPR-EXAMPLE"
        def read(query, **kwargs):
            issue = dict(number=10, title=group, body="<!-- tik:v4 created -->", authorAssociation="CONTRIBUTOR")
            if "author{login}" in query:
                issue["author"] = dict(login="github-actions")
            return {"issues": {"pageInfo": {"hasNextPage": False}, "nodes": [issue]}}
        with patch.object(history, "graphql", read):
            retry, = report.plan([(group, evidence())], ["v2.6.3"], {}, lookup=history.unlabelled)
        self.assertEqual(retry.decision, "review")

    def test_single_writer_trial(self):
        now = sentry.at("2026-12-20T21:00:00Z")
        pause = "2026-12-20T19:00:00Z"
        before = ("shadow", sentry.at("2026-12-20T18:00:00Z"))
        with self.assertRaises(RuntimeError):
            run.bounds("live", now, [before], pause)
        preview = ("shadow", sentry.at("2026-12-20T20:00:00Z"))
        start, _ = run.bounds("live", now, [preview], pause)
        self.assertEqual(start, sentry.at("2026-12-19T18:00:00Z"))

    def test_recovery_and_update(self):
        now = sentry.at("2026-12-15T14:00:00Z")
        last = sentry.at("2026-12-13T14:00:00Z")
        start, week = run.window(now, [("shadow", last)], "shadow")
        self.assertLess(start, last)
        self.assertEqual(week, (sentry.at("2026-12-07T00:00:00Z"), sentry.at("2026-12-14T00:00:00Z")))
        _, following = run.window(sentry.at("2026-12-21T14:37:00Z"), [("shadow", now)], "shadow")
        self.assertEqual(week[1], following[0])
        _, missed = run.window(sentry.at("2026-12-21T14:37:00Z"), [("shadow", last)], "shadow")
        self.assertEqual(missed, (week[0], following[1]))
        old = "My own research"
        content = run.replace_section(old, "Report A")
        updated = run.replace_section(content, "Report B")
        self.assertIn(old, updated)
        self.assertNotIn("Report A", updated)
        self.assertEqual(updated, run.replace_section(updated, "Report B"))

    def test_one_audit_comment(self):
        item = report.Entry("ENVIOUSWISPR-7D", evidence("error"), "needs-reopen", 4532)
        current = {"state": "closed", "closed_at": "2026-12-05T12:30:18Z",
                   "labels": [{"name": "tik-needs-review"}]}
        comments = []
        def post(path, **kw):
            self.assertEqual(path, "issues/4532/comments")
            comments.append({"body": kw["body"], "user": {"login": "github-actions[bot]"}})
        with patch.object(run, "update_tracker"), patch.object(run, "api", return_value=current), \
                patch.object(run, "pages", return_value=comments), patch.object(run, "write", post):
            run.publish([item, item], "", None, "2026-12-20")
        self.assertEqual(len(comments), 1)

    def test_only_errors(self):
        item = dict(id="1", shortId="ENVIOUSWISPR-X", issueCategory="error",
                    project=dict(id=sentry.PROJECT), lastSeen="2026-12-20T10:00:00Z")
        secret = "private-example-never-emit"
        tags = dict(environment="production", release="com.enviouswispr.app@2.6.3",
                    level="error", **{"app.build_type": "release"})
        event = dict(groupID="1", projectID=sentry.PROJECT, eventID=secret, user=dict(id=secret),
                     message=secret, dateCreated=item["lastSeen"],
                     tags=[dict(key=k, value=v) for k, v in tags.items()],
                     entries=[dict(type="exception", data=dict(values=[
                         dict(mechanism=dict(type="AppHang"), stacktrace=dict(framesOmitted=[1, 8]))]))])
        results = [({"data": [], "meta": {"fields": {"count()": 1}}}, ""), ([item], ""), ([event], "")]
        with patch.object(sentry, "read", side_effect=results) as reader:
            facts = list(sentry.collect("2026-12-20T09:00:00Z", "2026-12-20T11:00:00Z", {}))
            self.assertEqual(facts[0][1].stack, "omitted")
            self.assertNotIn(secret, str(report.render(report.plan(facts, ["v2.6.3"], {}))))
            for call in reader.call_args_list:
                path, params = call.args
                self.assertNotIn("feedback", str(params).lower())
                if path != "issues/1/events/":
                    self.assertIn("issue.category:error", params["query"].split())
        with self.assertRaises(ValueError):
            list(sentry.events(dict(item, issueCategory="feedback"), "", ""))


if __name__ == "__main__":
    unittest.main()
