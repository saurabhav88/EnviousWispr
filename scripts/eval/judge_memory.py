#!/usr/bin/env python3
"""behavior_judge.py with a memory: a grade already paid for is reused, not bought again.

Takes behavior_judge.py's arguments, writes its outputs and exits with its code, plus
  --fresh          do not read stored grades (still stores the new ones)
  --memory-dir DIR where grades are stored (default: shared by all worktrees)

Only the judge call is replaced. Aggregation, the second look, the receipt and the gate are
behavior_judge's own. Writes grade_reuse.json beside summary.json.

A grade is reused only when the whole payload, the whole system prompt, the served judge
identity and the pass (primary or adjudication) all match.

Also holds the stop rule of a staged "is arm better than arm" run (grade_exams.py --staged).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import random
import sys
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import behavior_judge as bj  # noqa: E402
from compare_arms_paired import exact_two_sided_binomial  # noqa: E402

DEFAULT_DIR = Path.home() / "Library/Application Support/EnviousWispr-dev/judge-memory"

STAGES = (100, 200, 400, 800)
WINNER_P = 0.005
CLOSE_MARGIN = 0.03
CLOSE_Z = 2.58
STOP_RULE = (f"looks at {', '.join(map(str, STAGES))} and all cases; WINNER: exact two-sided paired "
             f"sign test p < {WINNER_P}; TOO CLOSE (before the last look): "
             f"|difference| + {CLOSE_Z}*se < {CLOSE_MARGIN}; NOT PROVEN: all cases, p >= {WINNER_P}")


def stage_sizes(total: int) -> list[int]:
    return [n for n in STAGES if n < total] + [total]


def staged_order(set_name: str, ids) -> tuple[int, list[str]]:
    """The same shuffled order for every arm of one set."""
    seed = int(hashlib.sha256(f"staged:{set_name}".encode()).hexdigest()[:8], 16)
    order = sorted(ids)
    random.Random(seed).shuffle(order)
    return seed, order


def look(arm: dict[str, bool], versus: dict[str, bool], final: bool) -> dict:
    """One look at the graded prefix: `arm` and `versus` map case id -> passed."""
    if set(arm) != set(versus) or not arm:
        raise ValueError("a paired look needs the same, non-empty cases in both arms")
    n = len(arm)
    b = sum(1 for i in arm if arm[i] and not versus[i])
    c = sum(1 for i in arm if versus[i] and not arm[i])
    d = (b - c) / n
    se = math.sqrt(max((b + c) / n - d * d, 0.0)) / math.sqrt(n)
    p = exact_two_sided_binomial(b, c)
    if p < WINNER_P:
        verdict = "WINNER"
    elif final:
        verdict = "NOT PROVEN"
    elif abs(d) + CLOSE_Z * se < CLOSE_MARGIN:
        verdict = "TOO CLOSE"
    else:
        verdict = None
    return {"n": n, "arm_passed": sum(arm.values()), "versus_passed": sum(versus.values()),
            "only_arm": b, "only_versus": c, "difference": d, "se": se, "p": p, "verdict": verdict}


def grade_key(payload: dict, system: str, identity: str, pass_name: str) -> str:
    blob = json.dumps({"payload": payload,
                       "system_sha256": hashlib.sha256(system.encode("utf-8")).hexdigest(),
                       "judge": identity, "pass": pass_name},
                      sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


def readable(item) -> bool:
    """coerce_new_score turns junk into major_fail; storing that would keep the junk forever."""
    try:
        bj.coerce_new_score(item, False)
        return item.get("verdict") in bj.NEW_VERDICTS or item.get("severity") in bj.NEW_SEVERITIES
    except (AttributeError, TypeError, ValueError):
        return False


class Store:
    """One new file per run, so two processes never write the same file."""

    def __init__(self, directory: Path):
        self.directory = directory
        self.path = directory / f"{time.time_ns()}-{os.getpid()}-{uuid.uuid4().hex[:8]}.jsonl"
        self.lock = threading.Lock()

    def load(self) -> dict[str, dict]:
        grades: dict[str, dict] = {}
        for path in sorted(self.directory.glob("*.jsonl")):  # names start with the time: newest wins
            for line in path.read_bytes().split(b"\n"):
                try:
                    row = json.loads(line)
                    key, item = row["key"], row["item"]
                except (ValueError, KeyError, TypeError):
                    continue
                if isinstance(key, str) and readable(item):
                    grades[key] = item
        return grades

    def add(self, rows: list[tuple[str, dict]]) -> None:
        if not rows:
            return
        text = "".join(json.dumps({"key": k, "item": i}, ensure_ascii=False) + "\n" for k, i in rows)
        with self.lock:
            self.directory.mkdir(parents=True, exist_ok=True)
            with self.path.open("a", encoding="utf-8") as f:
                f.write(text)


def judge_identity_now(model: str) -> str | None:
    """The identity the receipt will record, or None when it cannot be trusted."""
    resolved, inherited = bj._resolved_judge_identity, os.environ.get("EW_JUDGE_IDENTITY")
    if resolved and inherited and resolved != inherited:
        return None
    identity = resolved or inherited
    if identity and (identity == model or identity.startswith(model + "@")):
        return identity
    return None


class Memory:
    def __init__(self, directory: Path, fresh: bool):
        self.store = Store(directory)
        self.fresh = fresh
        self.stored: dict[str, dict] | None = None
        self.pass_name: str | None = None  # None outside score_new: the old system never reuses
        self.keys: dict[str, str] = {}  # id -> key, for the batch being sent
        self.counts: dict[str, dict] = {}
        self.off_reason: str | None = None

    def install(self):
        """Replace the judge functions; returns the function that puts them back."""
        names = ("score_new", "select_adjudication_ids", "run_judge", "judge_chunk")
        real = {n: getattr(bj, n) for n in names}

        def score_new(*a, **kw):
            self.pass_name = "primary"
            try:
                return real["score_new"](*a, **kw)
            finally:
                self.pass_name = None

        def select_adjudication_ids(*a, **kw):
            self.pass_name = "adjudication"  # every judge call after the selection is the second look
            return real["select_adjudication_ids"](*a, **kw)

        def run_judge(model, system, payloads, chunk_size):
            if self.pass_name is None:
                return real["run_judge"](model, system, payloads, chunk_size)
            return self.run(real["run_judge"], model, system, payloads, chunk_size)

        def judge_chunk(model, system, cases, attempt=1):
            items = real["judge_chunk"](model, system, cases, attempt)
            if attempt == 1:  # a retry comes back through the first attempt
                self.keep(cases, items)
            return items

        bj.score_new, bj.select_adjudication_ids = score_new, select_adjudication_ids
        bj.run_judge, bj.judge_chunk = run_judge, judge_chunk

        def restore():
            for n, f in real.items():
                setattr(bj, n, f)
        return restore

    def keep(self, cases, items) -> None:
        sent = {str(c["id"]) for c in cases}
        rows = {}
        for item in items:
            if isinstance(item, dict):
                cid = str(item.get("id"))
                if cid in sent and cid in self.keys:
                    rows.pop(cid, None)  # a repeated id: the last answer counts, as in run_judge
                    if readable(item):
                        rows[cid] = (self.keys[cid], item)
        try:
            self.store.add(list(rows.values()))
        except OSError as e:
            print(f"[memory] could not store grades: {e}", file=sys.stderr)

    def run(self, real_run_judge, model, system, payloads, chunk_size):
        requested = [str(p["id"]) for p in payloads]
        identity = judge_identity_now(model)
        reused: dict[str, dict] = {}
        self.keys = {}
        if identity is None:
            self.off_reason = "judge identity unreadable"
            print("[memory] judge identity cannot be read: nothing reused, nothing stored",
                  file=sys.stderr)
        else:
            self.keys = {str(p["id"]): grade_key(p, system, identity, self.pass_name) for p in payloads}
            if not self.fresh:
                if self.stored is None:
                    self.stored = self.store.load()
                reused = {cid: self.stored[k] for cid, k in self.keys.items() if k in self.stored}
        send = [p for p in payloads if str(p["id"]) not in reused]
        raw = dict(reused)
        returned = 0
        if send:
            batch = real_run_judge(model, system, send, chunk_size)
            returned = len(batch.accepted)
            raw.update(batch.accepted)
            for cid in batch.unexpected:  # only the id matters: the receipt counts it
                raw.setdefault(cid, {})
        self.counts[self.pass_name] = {"requested": len(requested), "reused": len(reused),
                                       "sent": len(send), "returned": returned}
        return bj.reconcile_judge_batch(raw, requested)

    def report(self, out: Path) -> None:
        empty = {"requested": 0, "reused": 0, "sent": 0, "returned": 0}
        data = {"fresh": self.fresh, "off_reason": self.off_reason,
                **{p: self.counts.get(p, empty) for p in ("primary", "adjudication")}}
        (out / "grade_reuse.json").write_text(json.dumps(data, indent=1) + "\n")
        print("[memory] " + ", ".join(
            f"{p}: reused {data[p]['reused']}/{data[p]['requested']}, sent {data[p]['sent']}"
            for p in ("primary", "adjudication")) + (" (fresh)" if self.fresh else ""), file=sys.stderr)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    ap.add_argument("--fresh", action="store_true")
    ap.add_argument("--memory-dir", type=Path, default=DEFAULT_DIR)
    own, rest = ap.parse_known_args(sys.argv[1:] if argv is None else argv)
    out = argparse.ArgumentParser(add_help=False)
    out.add_argument("--out")
    out_dir = out.parse_known_args(rest)[0].out
    memory = Memory(own.memory_dir, own.fresh)
    restore = memory.install()
    saved_argv = sys.argv
    sys.argv = [bj.__file__, *rest]
    try:
        code = bj.main()
    finally:
        sys.argv = saved_argv
        restore()
    if memory.counts and out_dir:  # empty for the old system and --verdicts: no judge memory there
        memory.report(Path(out_dir))
    return code


if __name__ == "__main__":
    sys.exit(main())
