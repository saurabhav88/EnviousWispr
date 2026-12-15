#!/usr/bin/env python3
"""Azure prices, the usage ledger and the spend cap for the eval harness.

WHY THIS IS ITS OWN MODULE: `behavior_judge._rubric_identity()` hashes `behavior_judge.py`
whole, so a price edit there changed the rubric identity and made the sealed-exam grader
refuse every stored receipt (#4470). Nothing here reaches a prompt, a payload or a verdict.
Keep anything that can change a score OUT of this file. Same split as `release_gate.py`.
"""

from __future__ import annotations

import json
import os
import threading
from pathlib import Path
from typing import NamedTuple


class Price(NamedTuple):
    """USD per 1M tokens. Azure bills each prompt token at exactly one of the three input
    prices: plain input, cached (read from the prompt cache) or cache write."""
    input: float
    output: float
    cached: float
    cache_write: float


# Every price is a billed rate: Cost / UsageQuantity per meter from Azure Cost Management for
# 2026-11-05 to 2026-12-15, read 2026-12-15 (#4470). A deployment has a "flex" row only where
# the judge sends Flex, so a Flex ledger row for any other deployment is unpriced and refused.
AZURE_PRICES = {
    "gpt-6-1-sol": {"standard": Price(2.0, 10.0, 0.10, 2.50),
                    "flex": Price(1.0, 5.0, 0.05, 1.25)},
    "gpt-5-6-luna": {"standard": Price(0.20, 1.20, 0.02, 0.25)},
}
AZURE_TTS_PER_M_CHARS = 15.0  # neural text to speech, USD per 1M characters, same source

_ledger_lock = threading.Lock()
# Set once the cap is passed: every later Azure call in this process refuses before sending,
# even where a worker thread swallowed the first stop.
_spend_cap_hit = False


def record_usage(deployment: str, usage, tier: str = "standard") -> None:
    """Append one response's token counts to EW_JUDGE_USAGE_LOG when that variable names a
    file; otherwise do nothing. `tier` is the service tier that ANSWERED."""
    path = os.environ.get("EW_JUDGE_USAGE_LOG")
    if not path or not isinstance(usage, dict):
        return

    # Only integer token counts reach the ledger, never the response object itself: the ledger
    # is a plain file, and copying fields by name keeps anything else in a response out of it.
    def count(obj, name):
        v = obj.get(name) if isinstance(obj, dict) else None
        return int(v) if isinstance(v, int) and not isinstance(v, bool) else None
    prompt_details = usage.get("prompt_tokens_details")
    tokens = {"prompt_tokens": count(usage, "prompt_tokens") or 0,
              "completion_tokens": count(usage, "completion_tokens") or 0,
              "total_tokens": count(usage, "total_tokens") or 0,
              "reasoning_tokens": count(usage.get("completion_tokens_details"), "reasoning_tokens") or 0,
              "cached_tokens": count(prompt_details, "cached_tokens") or 0}
    # Written only when the response reports it: the reader prices "not reported" differently
    # from zero.
    cache_write = count(prompt_details, "cache_write_tokens")
    if cache_write is not None:
        tokens["cache_write_tokens"] = cache_write
    # The deployment is written as the price-table key it matches, so the ledger records only
    # names this file defines. An unpriced name is written as "unpriced", which the spend
    # reader refuses (azure_spend_usd raises on any deployment it cannot price).
    priced = next((k for k in AZURE_PRICES if k == deployment), "unpriced")
    line = json.dumps({"deployment": priced, "service_tier": tier, "usage": tokens},
                      sort_keys=True) + "\n"
    with _ledger_lock, open(path, "a", encoding="utf-8") as f:
        f.write(line)
    _enforce_spend_cap(path)


def _usage_cost(u: dict, price: Price) -> float:
    prompt = max(u.get("prompt_tokens", 0), 0)
    # `prompt_tokens` includes the cached and the cache-write ones. Both are bounded so a
    # malformed row can never price below zero plain tokens.
    cached = min(max(u.get("cached_tokens", 0), 0), prompt)
    uncached = prompt - cached
    # A row with no cache-write count (written before #4470) is priced as if every uncached
    # token was a cache write, the highest input price: the ledger must not read cheaper than
    # the bill, and Azure billed most uncached Sol input on this account that way (85% standard,
    # 98% Flex, same source as the prices).
    write = min(max(u.get("cache_write_tokens", uncached), 0), uncached)
    return ((uncached - write) * price.input + cached * price.cached
            + write * price.cache_write + u.get("completion_tokens", 0) * price.output) / 1e6


def azure_spend_usd(folder: Path) -> float:
    """Azure spend recorded in every `usage-*.jsonl` ledger in `folder`. An unpriced Azure
    deployment is an error, never zero: a cap that cannot price a call cannot enforce anything."""
    total = 0.0
    for log in sorted(folder.glob("usage-*.jsonl")):
        for raw in log.read_text(encoding="utf-8").splitlines():
            if not raw.strip():
                continue
            row = json.loads(raw)
            dep = row.get("deployment", "")
            if dep.startswith("anthropic/"):
                continue
            if dep == "azure-tts":
                total += row["chars"] / 1e6 * AZURE_TTS_PER_M_CHARS
                continue
            if dep not in AZURE_PRICES:
                raise RuntimeError(f"spend cap: no price for deployment {dep!r} in {log}")
            # A row written before #4467 has no tier; every such call was sent without one.
            tier = row.get("service_tier", "standard")
            if tier not in AZURE_PRICES[dep]:
                raise RuntimeError(
                    f"spend cap: no {tier!r} tier price for deployment {dep!r} in {log}")
            total += _usage_cost(row["usage"], AZURE_PRICES[dep][tier])
    return total


def _cap_ledger() -> Path | None:
    """The ledger a capped run must meter into, or None when no cap is set. A cap without a
    usable ledger is refused: it could not count what it is meant to stop."""
    cap = os.environ.get("EW_SPEND_CAP_USD")
    if not cap:
        return None
    path = os.environ.get("EW_JUDGE_USAGE_LOG", "")
    if not path or not Path(path).name.startswith("usage-") or not path.endswith(".jsonl"):
        raise SystemExit("SPEND CAP: EW_SPEND_CAP_USD needs EW_JUDGE_USAGE_LOG=<folder>/usage-*.jsonl")
    return Path(path)


def precheck_spend(deployment: str, reserve_usd: float | None = None) -> None:
    """Before any paid Azure request (#4450): the deployment must be priced and the ledger's
    spend plus a reserve for requests still in flight must stay under the cap. Runs on every
    request, so a restarted process over budget refuses before sending. Reserve: one worst-case
    judge request (16,000 output tokens at the highest output price of any tier, so a Flex
    call that falls back to the standard tier is covered) per concurrent worker (12),
    overridable with EW_SPEND_RESERVE_USD."""
    global _spend_cap_hit
    if _spend_cap_hit:
        raise SystemExit("SPEND CAP already passed in this process; refusing a new Azure call")
    ledger = _cap_ledger()
    if ledger is None:
        return
    if deployment != "azure-tts" and deployment not in AZURE_PRICES:
        raise SystemExit(f"SPEND CAP: no price for deployment {deployment!r}; refusing to send")
    if reserve_usd is None:
        reserve_usd = float(os.environ.get(
            "EW_SPEND_RESERVE_USD", 12 * 16000 / 1e6 * max(
                price.output for tiers in AZURE_PRICES.values() for price in tiers.values())))
    spent = azure_spend_usd(ledger.parent)
    cap = float(os.environ["EW_SPEND_CAP_USD"])
    if spent + reserve_usd > cap:
        _spend_cap_hit = True
        raise SystemExit(f"SPEND CAP: Azure spend ${spent:.2f} + reserve ${reserve_usd:.2f} "
                         f"would pass the ${cap:.2f} cap; refusing to send")


def _enforce_spend_cap(path: str) -> None:
    """Hard stop: when EW_SPEND_CAP_USD is set, every metered call re-sums the run's ledger
    folder and aborts the process once Azure spend passes the cap."""
    cap = os.environ.get("EW_SPEND_CAP_USD")
    if not cap:
        return
    if not Path(path).name.startswith("usage-") or not path.endswith(".jsonl"):
        raise SystemExit(f"SPEND CAP: ledger {path} must be named usage-*.jsonl to be counted")
    spent = azure_spend_usd(Path(path).parent)
    if spent > float(cap):
        global _spend_cap_hit
        _spend_cap_hit = True
        raise SystemExit(f"SPEND CAP: Azure spend ${spent:.2f} passed the ${float(cap):.2f} cap; stopping")
