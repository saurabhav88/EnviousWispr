"""Harness contracts for the read-only review trial and recipe selection."""
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recipe_scope
import check_recipes
import review_digest as tok


class Digest(unittest.TestCase):
    def test_review_history(self):
        # 5412 had a clean receipt followed by a real finding on the same HEAD.
        # 5426 had a stale unresolved marker but a resolved review conversation.
        for n, cid, resolved in [(5412, 4925775661, False), (5426, 4941174726, True)]:
            comment = dict(author=dict(login=tok.BOT), url=f"#discussion_r{cid}")
            replies = [dict(authorAssociation="OWNER")] if resolved else []
            thread = dict(isResolved=resolved, isOutdated=False, path="a", comments=[comment, *replies])
            pr = dict(number=n, body="## Known limits\nA caveat", reviewThreads=[thread],
                      mergeCommit=dict(oid="merge"), comments=[dict(body="codex-review-receipt:v1")])
            first, = tok.assess(pr, {}, lambda *_: True)
            self.assertEqual(first[1], "resolved" if resolved else "review")
            if not resolved:
                self.assertIn("file changed after merge", first[2])
                later, = tok.assess(pr, {(5412, cid): 5422}, lambda *_: True)
                self.assertEqual(later[1], "tracked")
            else:
                self.assertIn("maintainer replied", first[2])

    def test_one_recipe_per_explicit_parent(self):
        class Reader:
            issue_recipe_document = staticmethod(lambda n, body: json.loads(body))
            Refusal = ValueError

        earlier = dict(number=5433, body='{"parent_issue":5414}')
        with patch("recipe_scope.subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = json.dumps([[earlier]])
            for parent, number in [(5414, 5433), (5415, 5437)]:
                recipe_scope.check_parent(dict(parent_issue=parent), number, ".", Reader)
            with self.assertRaisesRegex(ValueError, "#5433"):
                recipe_scope.check_parent(dict(parent_issue=5414), 5437, ".", Reader)

    def test_reconcile(self):
        def marker(author, status):
            return dict(user=dict(login=author), body=check_recipes.MARKER + "\n## Recipe check: " + status)
        red = marker("github-actions[bot]", "not runnable as it stands")
        self.assertIsNone(check_recipes.verdict([marker("other", "not runnable")]))
        issues = [dict(number=i, comments=1) for i in range(3)]
        answers = [[red], [red, marker("github-actions[bot]", "RUNNABLE")], []]
        with patch.object(check_recipes, "pages", side_effect=[issues, *answers]):
            self.assertEqual(list(check_recipes.warnings()), [0])


if __name__ == "__main__":
    unittest.main()
