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

    def test_serious_crash(self):
        tags = ["v2.6.5", "v2.6.4"]
        old = policy.Evidence("v2.6.3", "crash", 500, 50, "recording", "app")
        self.assertEqual(policy.decide(old, tags), "new")
        self.assertEqual(policy.priority(old), "P0-critical")
        # Three people on three different days are still three people.
        slow = policy.Evidence("v2.6.3", "crash", 1, 1, "recording", "app", spread=3)
        self.assertEqual(policy.decide(slow, tags), "new")
        self.assertEqual(policy.decide(evidence(n=2), tags), "review")
        # One person in a crash loop, the day after the next version came out.
        loop = policy.Evidence("v2.6.4", "crash", 7, 1, "dev-infra", "unclear")
        self.assertEqual(policy.decide(loop, tags), "new")
        self.assertEqual(policy.decide(policy.Evidence("v2.6.4", "crash", 2, 1, "dev-infra", "unclear"),
                                       tags), "review")

    def test_serious_freeze(self):
        tags = ["v2.6.5", "v2.6.4"]
        seen = (("v2.6.4", 5), ("v2.6.5", 1))
        def freeze(release="v2.6.5", stack="app", spread=6, seen=seen, kind="hang"):
            return policy.Evidence(release, kind, 1, 1, "app-ui", stack, spread=spread, seen=seen)
        for kind in policy.FREEZES:
            self.assertEqual(policy.decide(freeze(kind=kind), tags), "new")
        self.assertEqual(policy.priority(freeze()), "P2-medium")
        for quiet in [freeze(spread=2), freeze(stack="unclear"), freeze(stack="omitted"),
                      freeze(release="v2.6.4", seen=(("v2.6.4", 6),))]:
            self.assertEqual(policy.decide(quiet, tags), "weekly")
        self.assertEqual(policy.decide(freeze(), tags, prior="open"), "tracked")
        # After a close, three people on one version that has the fix.
        self.assertEqual(policy.decide(freeze(), tags, prior="closed"), "weekly")
        back = freeze(seen=(("v2.6.5", 3),))
        self.assertEqual(policy.decide(back, tags, prior="closed", fixed="fixed-and-released"), "needs-reopen")
        self.assertEqual(policy.decide(back, tags, prior="closed", fixed="older-than-fix"), "weekly")
        # A freeze with its own issue stays in the weekly table as well.
        daily, weekly = report.render(report.plan([("ENVIOUSWISPR-N8", freeze())], tags, {}))
        self.assertIn("| ENVIOUSWISPR-N8 |", daily)
        self.assertIn("| ENVIOUSWISPR-N8 |", weekly)

    def test_several_closed_issues(self):
        tags = ["v2.6.5", "v2.6.4"]
        closed = [dict(number=n, state="CLOSED", closedAt=f"2026-12-0{n}T00:00:00Z", comments=[])
                  for n in (1, 3, 2)]
        cases = {"ENVIOUSWISPR-X": closed}
        item, = report.plan([("ENVIOUSWISPR-X", evidence(n=3, release="v2.6.5"))], tags, cases)
        self.assertEqual((item.decision, item.issue), ("needs-reopen", 3))
        small, = report.plan([("ENVIOUSWISPR-X", evidence(n=1, release="v2.6.5"))], tags, cases)
        self.assertEqual((small.decision, small.issue), ("review", None))
        # A fix named on any of the closed issues still excludes older versions.
        closed[0]["comments"] = [dict(authorAssociation="OWNER", createdAt="2026-12-01T00:00:00Z",
                                      body="merged as 18c0e68422dc2c2ef15e31656ef4e5fcd39a6c6c")]
        prefix, = report.plan([("ENVIOUSWISPR-X", evidence(n=3, release="v2.6.2"))],
                              ["v2.6.3", "v2.6.2"], cases)
        self.assertEqual(prefix.decision, "pre-fix")

    def test_declined_freeze(self):
        e = policy.Evidence("v2.6.5", "hang", 3, 1, "app-ui", "app", spread=3, seen=(("v2.6.5", 3),))
        case = dict(number=9, state="CLOSED", closedAt="2026-12-01T00:00:00Z", comments=[])
        cases = {"ENVIOUSWISPR-X": [case]}
        def decision():
            item, = report.plan([("ENVIOUSWISPR-X", e)], ["v2.6.5", "v2.6.4"], cases)
            return item
        self.assertEqual(decision().decision, "needs-reopen")
        self.assertIn("(3 IDs over the longer count)", decision().render())
        case["comments"] = [dict(authorAssociation="OWNER", createdAt="2026-12-01T00:00:00Z",
                                 body="<!-- tik-close: class=by-design fix-commit=none -->")]
        self.assertEqual(decision().decision, "weekly")

    def test_freeze_stack(self):
        tags = dict(environment="production", release="com.enviouswispr.app@2.6.5",
                    level="error", **{"app.build_type": "release"})
        def freeze(frame, **extra):
            return dict(user=dict(id="a"), tags=[dict(key=k, value=v) for k, v in {**tags, **extra}.items()],
                        entries=[dict(type="exception", data=dict(values=[
                            dict(mechanism=dict(type="AppHang"), stacktrace=dict(frames=[frame]))]))])
        # Symbolicated app code often has no file name and no listed type.
        ours = freeze(dict(inApp=True, function="HistoryCatalog.Cursor.next"))
        system = freeze(dict(inApp=False, function="mach_msg2_trap"))
        entry = freeze(dict(inApp=True, function="main", filename="EnviousWisprApp.swift"))
        def stack(*events):
            fact, = policy.reduce_events(events)
            return fact.stack
        self.assertEqual(stack(ours), "app")
        self.assertEqual(stack(ours, system, system), "unclear")
        self.assertEqual(stack(entry), "unclear")
        # One older report with our code does not outweigh three system reports.
        old = freeze(dict(inApp=True, function="HistoryCatalog.Cursor.next"), release="com.enviouswispr.app@2.6.4")
        facts = list(policy.reduce_events([old, system, system, system]))
        self.assertEqual([f.stack for f in facts], ["unclear", "unclear"])
        fake, = policy.reduce_events([freeze(ours["entries"][0], synthetic="true")])
        self.assertEqual(fake.kind, "dev")

    def test_spread_keeps_no_identity(self):
        rows = [dict(release="com.enviouswispr.app@" + v, user=u) for v, u in
                [("2.6.5", "id:a"), ("2.6.4", "id:a"), ("2.6.4", "id:b"), ("2.6.4-dev", "id:c"), ("2.6.4", None)]]
        item = dict(id="1", shortId="ENVIOUSWISPR-X", issueCategory="error", project=dict(id=sentry.PROJECT))
        answer = ({"data": rows, "meta": {"fields": {"last_seen()": "date"}}}, "")
        with patch.object(sentry, "read", return_value=answer) as reader:
            self.assertEqual(sentry.spread(item, "a", "b"), (2, (("v2.6.4", 2), ("v2.6.5", 1))))
            query = reader.call_args.args[1]["query"].split()
            self.assertIn("issue:ENVIOUSWISPR-X", query)
            self.assertFalse([q for q in query if q.startswith("issue.category")])
            with self.assertRaises(ValueError):
                sentry.spread(dict(item, issueCategory="feedback"), "a", "b")
        # A version counts as seen even when its only report has no identity.
        nobody = {"data": [*rows, dict(release="com.enviouswispr.app@2.6.6", user=None)], "meta": answer[0]["meta"]}
        with patch.object(sentry, "read", return_value=(nobody, "")):
            self.assertEqual(sentry.spread(item, "a", "b"),
                             (2, (("v2.6.4", 2), ("v2.6.5", 1), ("v2.6.6", 0))))
        # The newest version can be on the second page.
        last = ({"data": [dict(release="com.enviouswispr.app@2.6.6", user="id:z")], "meta": answer[0]["meta"]}, "")
        link = '<https://us.sentry.io/api/0/x/?cursor=0:100:0>; rel="next"; results="true"'
        with patch.object(sentry, "read", side_effect=[(answer[0], link), last]):
            self.assertEqual(sentry.spread(item, "a", "b"),
                             (3, (("v2.6.4", 2), ("v2.6.5", 1), ("v2.6.6", 1))))
        answer[0]["data"] = []
        with patch.object(sentry, "read", return_value=answer), self.assertRaises(ValueError):
            sentry.spread(item, "a", "b")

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
        with patch.object(history, "graphql", read), patch.object(history, "discussed", return_value=False):
            retry, = report.plan([(group, evidence())], ["v2.6.3"], {}, lookup=history.unlabelled)
        self.assertEqual(retry.decision, "review")

    def test_named_in_open_comment(self):
        found = dict(incomplete_results=False, items=[dict(number=5306), dict(number=1780)])
        def check(body, author="OWNER"):
            def comments(path):
                self.assertTrue(path.startswith("issues/1780/"))
                return [dict(body=body, author_association=author)]
            with patch.object(history, "api", return_value=found), patch.object(history, "pages", comments):
                return history.discussed("ENVIOUSWISPR-KP")
        self.assertTrue(check("New evidence (Sentry `ENVIOUSWISPR-KP`, 90 days)"))
        self.assertFalse(check("ENVIOUSWISPR-KPA"))
        self.assertFalse(check("ENVIOUSWISPR-KP", author="NONE"))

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
