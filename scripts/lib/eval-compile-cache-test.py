#!/usr/bin/env python3
"""Self-test for scripts/lib/eval-compile-cache.py against a private git repository."""
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

HELPER = Path(__file__).with_name("eval-compile-cache.py")
spec = importlib.util.spec_from_file_location("eval_compile_cache", HELPER)
cache = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cache)


class EvalCompileCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ew-eval-cache-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "repo"
        self.root.mkdir()
        os.environ["EW_EVAL_TOOLCHAIN_VERSION"] = "swift 6.3 (test)"
        self.addCleanup(os.environ.pop, "EW_EVAL_TOOLCHAIN_VERSION", None)
        self.git("init", "-q")
        self.git("config", "user.email", "t@example.invalid")
        self.git("config", "user.name", "t")
        for path in cache.INPUT_PATHS:
            target = self.root / path
            if "." in Path(path).name:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(f"{path}\n")
            else:
                target.mkdir(parents=True, exist_ok=True)
                (target / "A.swift").write_text("let a = 1\n")
        (self.root / "notes.txt").write_text("not an input\n")
        self.commit()

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), *args], check=True,
                              capture_output=True, text=True).stdout

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "x")

    def key(self):
        return cache.key(str(self.root))

    def test_clean_tree_has_a_stable_key(self):
        first = self.key()
        self.assertEqual(len(first), 64)
        self.assertEqual(self.key(), first)

    def test_a_committed_input_change_changes_the_key(self):
        before = self.key()
        (self.root / "Sources/A.swift").write_text("let a = 2\n")
        self.commit()
        self.assertNotEqual(self.key(), before)

    def test_a_change_outside_the_inputs_keeps_the_key(self):
        before = self.key()
        (self.root / "notes.txt").write_text("changed\n")
        self.commit()
        self.assertEqual(self.key(), before)

    def test_a_toolchain_change_changes_the_key(self):
        before = self.key()
        os.environ["EW_EVAL_TOOLCHAIN_VERSION"] = "swift 6.4 (test)"
        self.assertNotEqual(self.key(), before)

    def test_uncommitted_untracked_or_ignored_inputs_give_no_key(self):
        (self.root / "Sources/A.swift").write_text("let a = 3\n")
        self.assertEqual(self.key(), "")
        self.git("checkout", "--", "Sources/A.swift")
        (self.root / "Sources/B.swift").write_text("let b = 1\n")
        self.assertEqual(self.key(), "")
        (self.root / "Sources/B.swift").unlink()
        (self.root / ".gitignore").write_text("Sources/Generated.swift\n")
        self.commit()
        (self.root / "Sources/Generated.swift").write_text("let g = 1\n")
        self.assertEqual(self.key(), "")

    def test_ignored_resolution_records_do_not_block_a_key(self):
        (self.root / ".gitignore").write_text("Package.resolved\n.DS_Store\n")
        self.commit()
        (self.root / "scripts/eval/apple_runner/Package.resolved").write_text("{}\n")
        (self.root / "Sources/.DS_Store").write_text("x")
        self.assertEqual(len(self.key()), 64)

    def test_a_missing_input_path_fails(self):
        self.git("rm", "-rq", "scripts/eval/prompt_render")
        self.git("commit", "-qm", "rm")
        with self.assertRaises(subprocess.CalledProcessError):
            self.key()

    def test_record_then_check(self):
        store = Path(self.temp.name) / "store"
        cache.STORE = store
        k = self.key()
        self.assertEqual(cache.main(["check", k]), 1)
        self.assertEqual(cache.main(["record", k]), 0)
        self.assertEqual(cache.main(["check", k]), 0)
        self.assertEqual(cache.main(["check", "0" * 64]), 1)
        self.assertEqual(cache.main(["check", "short"]), 2)


if __name__ == "__main__":
    unittest.main()
