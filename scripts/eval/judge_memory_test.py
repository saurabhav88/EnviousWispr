#!/usr/bin/env python3
"""judge_memory.py offline: the judge transport is a fake with a counter; no network."""
from __future__ import annotations

import contextlib
import io
import json
import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import behavior_judge as bj  # noqa: E402
import judge_memory as jm  # noqa: E402

RESULTS: list[bool] = []


def check(name: str, ok: bool, detail: str = "") -> None:
    RESULTS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f" -> {detail}" if detail and not ok else ""))


class Crash(BaseException):
    pass


class Judge:
    """Stands in for the transport, so the real chunking, retry and reconciliation run."""

    def __init__(self):
        self.identity = "azure/gpt-6-1-sol@aaaaaaaaaaaa"
        self.sent: list[str] = []
        self.calls = 0
        self.die_after: int | None = None
        self.fail_once = False
        self.junk: set[str] = set()

    def dispatch(self, model, system, user):
        self.calls += 1
        if self.die_after is not None and self.calls > self.die_after:
            raise Crash()
        if self.fail_once:
            self.fail_once = False
            raise RuntimeError("transient")
        items = []
        for c in json.loads(user.split("\n", 1)[1]):
            self.sent.append(c["id"])
            if c["id"] in self.junk:
                items.append({"id": c["id"], "severity": "S0"})  # no verdict: scored as a fail
                continue
            bad = "bad" in c.get("candidate_output", "")  # old-system payloads differ
            # The send number differs between the two looks, so a mixed-up pass shows in per_case.
            items.append({"id": c["id"], "verdict": "major_fail" if bad else "pass",
                          "severity": "S3" if bad else "S0",
                          "rationale": f"send {self.sent.count(c['id'])}"})
        return json.dumps(items)

    def preflight(self, model):
        bj._resolved_judge_identity = self.identity
        bj._azure_pinned_model = "fake-model"


def write(path: Path, rows: list[dict]) -> Path:
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return path


class Bench:
    def __init__(self, root: Path, n: int = 40):
        self.root = root
        self.memory = root / "memory"
        self.corpus = [{"id": f"c{i:02d}", "behavior": "filler_removal", "asr_input": f"um text {i}",
                        "expected_output": f"Text {i}."} for i in range(n)]
        self.cands = [{"id": r["id"], "candidate": ("bad " if i < 3 else "") + f"Text {i}."}
                      for i, r in enumerate(self.corpus)]
        self.judge = Judge()
        self.runs = 0
        self.log = ""

    def run(self, *extra: str, blind: bool = True) -> Path:
        self.runs += 1
        out = self.root / f"out{self.runs}"
        bj.dispatch_judge, bj.preflight_judge = self.judge.dispatch, self.judge.preflight
        self.judge.sent, self.judge.calls = [], 0
        args = ["--corpus", str(write(self.root / "corpus.jsonl", self.corpus)),
                "--candidates", str(write(self.root / "cands.jsonl", self.cands)),
                "--out", str(out), "--memory-dir", str(self.memory), *(["--blind"] if blind else []), *extra]
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            try:
                jm.main(args)
            finally:
                self.log = err.getvalue()
        return out


def reuse(out: Path) -> dict:
    return json.loads((out / "grade_reuse.json").read_text())


@contextlib.contextmanager
def bench():
    with tempfile.TemporaryDirectory() as t:
        yield Bench(Path(t))


def stop_rule() -> None:
    def arms(n, only_arm, only_versus):
        arm = {i: not (only_arm <= i < only_arm + only_versus) for i in range(n)}
        return arm, {i: not i < only_arm for i in range(n)}

    r = jm.look(*arms(100, 9, 0), final=False)
    check("9 one-sided cases win (p = 2/2^9)", r["verdict"] == "WINNER" and r["p"] == 2 / 2 ** 9, str(r))
    r = jm.look(*arms(100, 8, 0), final=False)
    check("8 one-sided cases do not (p = 2/2^8)", r["verdict"] is None, str(r))
    r = jm.look(*arms(100, 0, 9), final=False)
    check("the other arm can be the winner", r["verdict"] == "WINNER" and r["difference"] == -0.09, str(r))
    check("equal arms are TOO CLOSE", jm.look(*arms(100, 0, 0), final=False)["verdict"] == "TOO CLOSE")
    # b=c=4: 2.58*sqrt(8/n)/sqrt(n) is below 0.03 only from n=244.
    check("TOO CLOSE needs the whole interval inside 3 points",
          jm.look(*arms(243, 4, 4), final=False)["verdict"] is None
          and jm.look(*arms(244, 4, 4), final=False)["verdict"] == "TOO CLOSE")
    check("the last look is WINNER or NOT PROVEN, never TOO CLOSE",
          jm.look(*arms(100, 0, 0), final=True)["verdict"] == "NOT PROVEN"
          and jm.look(*arms(100, 9, 0), final=True)["verdict"] == "WINNER")
    check("a large set with many split cases still gets a verdict",
          jm.look(*arms(1200, 600, 600), final=True)["verdict"] == "NOT PROVEN")
    check("looks are 100, 200, 400, 800, then all",
          [jm.stage_sizes(n) for n in (80, 100, 150, 1000)]
          == [[80], [100], [100, 150], [100, 200, 400, 800, 1000]])
    ids = [f"c{i}" for i in range(50)]
    seed, order = jm.staged_order("de_primary", ids)
    check("the order depends on the set only, not on the input order",
          jm.staged_order("de_primary", reversed(ids)) == (seed, order)
          and sorted(order) == sorted(ids) and order != ids
          and jm.staged_order("fr_primary", ids)[1] != order)


def main() -> int:
    os.environ.pop("EW_JUDGE_IDENTITY", None)
    bj.HTTP_JUDGE_MAX_WORKERS = 1
    bj._judge_retry_delay = lambda attempt: 0.0
    stop_rule()

    with bench() as b:
        first = b.run()
        r = reuse(first)
        n_first = len(b.judge.sent)
        check("first run sends all", r["primary"]["sent"] == 40 and r["primary"]["reused"] == 0
              and n_first == 40 + r["adjudication"]["sent"] and r["adjudication"]["sent"] >= 15, str(r))
        second = b.run()
        r2 = reuse(second)
        check("second run sends nothing", b.judge.sent == [] and r2["primary"]["reused"] == 40
              and r2["adjudication"]["reused"] == r2["adjudication"]["requested"] == r["adjudication"]["requested"],
              str(r2))
        check("second run gives byte-identical per_case",
              (first / "per_case.jsonl").read_bytes() == (second / "per_case.jsonl").read_bytes())
        receipt = json.loads((second / "summary.json").read_text())
        check("a fully reused receipt is still complete",
              receipt["cacheable"] is True and receipt["meta"]["judge_service_tiers"] == {}
              and receipt["meta"]["judge_identity"] == b.judge.identity
              and receipt["meta"]["judge_model_version"] == "fake-model", json.dumps(receipt["meta"]))

        b.cands[20]["candidate"] = "Changed."
        b.run()
        check("one changed field sends only that case", set(b.judge.sent) == {"c20"}, str(b.judge.sent))
        b.cands[20]["candidate"] = "Text 20."

        fresh = b.run("--fresh")
        check("--fresh sends all", len(b.judge.sent) == n_first and reuse(fresh)["fresh"] is True
              and reuse(fresh)["primary"]["reused"] == 0, str(reuse(fresh)))

        b.judge.identity = "azure/gpt-6-1-sol@bbbbbbbbbbbb"
        check("another judge identity reuses nothing", reuse(b.run())["primary"]["reused"] == 0)
        b.judge.identity = "azure/gpt-6-1-sol@aaaaaaaaaaaa"

        system = bj.BLIND_JUDGE_SYSTEM
        bj.BLIND_JUDGE_SYSTEM = system + " Changed."
        check("another system prompt reuses nothing", reuse(b.run())["primary"]["reused"] == 0)
        bj.BLIND_JUDGE_SYSTEM = system

        check("sighted does not reuse blind grades", reuse(b.run(blind=False))["primary"]["reused"] == 0)

        b.judge.identity = None
        off = b.run()
        check("unreadable identity reuses nothing and says so",
              reuse(off)["primary"]["reused"] == 0 and "cannot be read" in b.log, b.log)
        b.judge.identity = "azure/gpt-6-1-sol@cccccccccccc"
        check("and stored nothing for later", reuse(b.run())["primary"]["reused"] == 0)

    with bench() as b:
        b.run("--no-adjudicate")
        r = reuse(b.run())
        check("a primary grade is never used as the second look",
              r["primary"]["reused"] == 40 and r["adjudication"]["reused"] == 0
              and r["adjudication"]["sent"] == len(b.judge.sent) >= 15, str(r))

    with bench() as b:
        b.judge.die_after = 2
        with contextlib.suppress(Crash):
            b.run()
        b.judge.die_after = None
        r = reuse(b.run("--no-adjudicate"))
        check("after a crash only the missing cases are sent",
              r["primary"]["reused"] == 16 and r["primary"]["sent"] == 24, str(r))

    with bench() as b:
        b.judge.fail_once = True
        b.run("--no-adjudicate")
        lines = [l for p in b.memory.glob("*.jsonl") for l in p.read_text().splitlines()]
        check("a retried chunk is stored once", len(lines) == 40, str(len(lines)))

    with bench() as b:
        b.judge.junk = {"c07"}
        b.run("--no-adjudicate")
        b.judge.junk = set()
        b.run("--no-adjudicate")
        check("an unreadable item is not stored", b.judge.sent == ["c07"], str(b.judge.sent))

    with bench() as b:
        full = b.corpus, b.cands
        b.corpus, b.cands = full[0][:20], full[1][:20]
        b.run("--no-adjudicate")
        b.corpus, b.cands = full[0][20:], full[1][20:]
        b.run("--no-adjudicate")
        files = sorted(b.memory.glob("*.jsonl"))
        with files[0].open("ab") as f:
            f.write(b'{"key": "x", "item": {"verd\xff\n[1]\n{"key"')
        b.corpus, b.cands = full
        r = reuse(b.run("--no-adjudicate"))
        check("two store files are both read and damaged lines are skipped",
              len(files) == 2 and r["primary"]["reused"] == 40, str(r))

    with bench() as b:
        for _ in range(2):
            out = b.run("--system", "old", "--reps", "2")
        check("the old system bypasses the store", len(b.judge.sent) == 80 and not b.memory.exists()
              and not (out / "grade_reuse.json").exists(), str(len(b.judge.sent)))
        verdicts = write(b.root / "verdicts.jsonl", [{"id": r["id"], "verdict": "pass"} for r in b.corpus])
        out = b.run("--verdicts", str(verdicts))
        check("--verdicts bypasses the store", b.judge.sent == [] and not b.memory.exists()
              and not (out / "grade_reuse.json").exists())

    print(f"\n{sum(RESULTS)} PASS, {len(RESULTS) - sum(RESULTS)} failed")
    return 0 if all(RESULTS) else 1


if __name__ == "__main__":
    raise SystemExit(main())
