#!/usr/bin/env python3
"""The weekly cloud model routine's ONE owner of permitted automated list changes (#4353 PR 5,
D7 Receipt and proposal contract; founder decisions 10-12). Standard library only, offline.
It ADDS rows for new models and, from receipt schema 2 (#5339, superseding founder decision 14
for hiding only), HIDES a visible row whose same-run retirement probe got HTTP 404 after a
complete catalog omitted it. From receipt schema 3 (#5393, founder 2026-12-14) it also SETS or
CLEARS a visible row's `fastMode` from that row's same-run fast probe: set on a reply that says
the fast lane answered, cleared only on an explicit refusal of the fast lane. It never un-hides,
deletes, reorders or otherwise edits a row.

It publishes three files: the schema-2 list (`cloud-models-v2.json`, website and bundled copies)
and the schema-1 copy installed older apps read, derived by `validate-list.py` `derive_v1`.

  propose.py generate --base REV --receipt FILE --context FILE
                      --output-root DIR --result FILE [--repo DIR]
  propose.py check    --base REV --receipt FILE --context FILE
                      --result FILE --current-root DIR --target-base REV [--repo DIR]
  propose.py --self-test

`generate` and `check` call the same permission engine (`plan`). `check` is read-only: it
recomputes the result from the same evidence and requires the current list files and result
file to be exactly those bytes, so every other change is refused.

Inputs and trust (see README.md):
- `--base` is the recorded base: the commit the routine ran on. It must resolve to a commit
  whose full id equals the receipt's and the context's `sourceSHA`; its list bytes must hash
  to the receipt's recorded list hash. Git or read failures refuse; nothing defaults to empty.
- `--context` is what the AUTHENTICATED caller (the workflow or Stage 2, which obtained the
  receipt from GitHub) states about the run. This script only compares it with the receipt;
  a match here is not GitHub authentication.
- The receipt is data. No field is executed; refusal messages name fields, never values.

Exit 0: generated or checked. Exit 1: refused (one controlled reason on stderr). Exit 2: usage.
"""

import argparse
import copy
import datetime
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
PUBLIC = "website/public/cloud-models-v2.json"
BUNDLED = "Sources/EnviousWispr/Resources/cloud-models-v2.json"
# #5393: derived from PUBLIC for installed apps that read schema 1; never edited on its own.
PUBLIC_V1 = "website/public/cloud-models.json"
# The bundled schema-1 copy before #5393. A run measured at a commit from before the move holds
# only PUBLIC_V1 and this file; it is replayed in that layout (`list_pair`).
LEGACY_BUNDLED = "Sources/EnviousWispr/Resources/cloud-models.json"
PROVIDERS = ("openAI", "claude", "gemini")
INPUT_IDS = ("realDictations[0]", "realDictations[1]", "realDictations[2]")
RECEIPT_SCHEMAS = {1, 2, 3}
RESULT_SCHEMA = 1
CONTEXT_SCHEMA = 1
CONTEXT_FIELDS = ("repository", "workflow", "runID", "runAttempt", "event", "ref", "sourceSHA")
OUTCOMES = {"success", "partial", "failure", "nochange"}
PHASES = {"fallback", "screening", "confirmation"}
# Schema 2 adds this phase: a listed row probed after a complete catalog omitted it (#5339).
RETIREMENT = "retirement"
RETIREMENT_PAIRS = 5  # CloudModelRoutinePolicy.retirementProbesPerProvider
# Schema 3 adds this phase: one send asking a listed row's model for its fast lane (#5393).
FAST = "fast"
FAST_PAIRS = 100  # CloudModelRoutineCalls.Limits.fastPairsPerProvider
FAST_PROVIDERS = ("openAI", "claude")
# The reply fields the Swift meter reads, as a closed vocabulary (`CloudModelRoutine.fastEcho`).
FAST_ECHOES = {"fast", "priority", "default", "flex", "auto", "standard", "absent", "other", "refused"}
# What each provider says when its fast lane answered (OpenAI echoes `priority` for models up to
# GPT-5.6; Anthropic reports `usage.speed`).
FAST_SERVED = {"openAI": {"fast", "priority"}, "claude": {"fast"}}
FAST_VERDICTS = {"fast", "notFast", "unknown"}
PROVIDER_NAMES = {"openAI": "OpenAI", "claude": "Anthropic", "gemini": "Google"}
ERROR_CLASSES = {
    "requestRejected", "notAvailable", "keyRejected", "quotaOrRate", "transient",
    "unusableOutput", "harnessRefused", "other",
}
SEARCH_OUTCOMES = {
    "passed", "requestRejectedSearchExhausted", "noQualifyingSetting", "interrupted",
    "fallbackOutsideMenu",
}
SHA_RE = re.compile(r"[0-9a-f]{64}")
COMMIT_RE = re.compile(r"[0-9a-f]{40}")
INSTANT_FORMAT = "%Y-%m-%dT%H:%M:%SZ"


def _load_validator():
    spec = importlib.util.spec_from_file_location("validate_list", HERE / "validate-list.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


validate_list = _load_validator()


class Refused(Exception):
    """A controlled refusal. Messages name fields and rules, never receipt or provider text."""


# MARK: - Strict readers


def keys(obj, path, required, optional=()):
    if not isinstance(obj, dict):
        raise Refused(f"{path} is not an object")
    unknown = sorted(set(obj) - set(required) - set(optional))
    if unknown:
        raise Refused(f"{path} has unknown key {unknown[0]}")
    missing = sorted(set(required) - set(obj))
    if missing:
        raise Refused(f"{path} is missing {missing[0]}")
    return obj


def string(value, path, allowed=None):
    if not isinstance(value, str) or value == "":
        raise Refused(f"{path} is not text")
    if allowed is not None and value not in allowed:
        raise Refused(f"{path} is not an allowed value")
    return value


def integer(value, path, minimum=0, maximum=None):
    if isinstance(value, bool) or not isinstance(value, int):
        raise Refused(f"{path} is not an integer")
    if value < minimum or (maximum is not None and value > maximum):
        raise Refused(f"{path} is out of range")
    return value


def boolean(value, path):
    if not isinstance(value, bool):
        raise Refused(f"{path} is not a boolean")
    return value


def array(value, path):
    if not isinstance(value, list):
        raise Refused(f"{path} is not an array")
    return value


def sha256_hex(value, path):
    if not isinstance(value, str) or not SHA_RE.fullmatch(value):
        raise Refused(f"{path} is not a SHA-256 hex digest")
    return value


def instant(value, path):
    if not isinstance(value, str):
        raise Refused(f"{path} is not an ISO 8601 UTC instant")
    try:
        return datetime.datetime.strptime(value, INSTANT_FORMAT).replace(
            tzinfo=datetime.timezone.utc)
    except ValueError:
        raise Refused(f"{path} is not an ISO 8601 UTC instant")


def day(value, path):
    try:
        return validate_list.calendar_date(value, path)
    except validate_list.Invalid:
        raise Refused(f"{path} is not a list date")


def utc_day(moment):
    return moment.strftime("%Y-%m-%d")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def load_json(data, path):
    try:
        return json.loads(data.decode("utf-8"), parse_constant=_reject_constant)
    except (UnicodeDecodeError, ValueError):
        raise Refused(f"{path} is not JSON")


def _reject_constant(_name):
    raise ValueError("not JSON")


# MARK: - Request labels (a format mapping only; no model rules)


def request_label(provider, request):
    """The routine's setting label for a list request object."""
    if provider == "openAI":
        return f"openAI:{request['openAIEffort']}/{request['temperature']}"
    if provider == "claude":
        return f"claude:{request['claudeShape']}"
    thinking = request["geminiThinking"]
    if thinking == "none":
        return "gemini:none"
    if "level" in thinking:
        return f"gemini:level:{thinking['level']}"
    return f"gemini:budget:{thinking['budget']}"


def openai_params(label):
    """The strippable OpenAI parameters a label's request sends, from the label's own fields."""
    effort, temperature = label[len("openAI:"):].split("/")
    params = []
    if effort != "omit":
        params.append("reasoning_effort")
    if temperature == "include":
        params.append("temperature")
    return sorted(params)


# MARK: - Inputs


def parse_context(data):
    context = keys(load_json(data, "context"), "context", ("schema", "receiptSHA256") + CONTEXT_FIELDS)
    if integer(context["schema"], "context.schema", 1) != CONTEXT_SCHEMA:
        raise Refused("context.schema is not supported")
    for field in CONTEXT_FIELDS:
        string(context[field], f"context.{field}")
    if not COMMIT_RE.fullmatch(context["sourceSHA"]):
        raise Refused("context.sourceSHA is not a full commit id")
    sha256_hex(context["receiptSHA256"], "context.receiptSHA256")
    return context


def parse_call_id(value, path):
    ident = keys(value, path, ("attempt", "call"))
    integer(ident["attempt"], f"{path}.attempt", 1)
    call = keys(ident["call"], f"{path}.call", ("input", "model", "phase", "provider", "setting"))
    integer(call["input"], f"{path}.call.input", 0, 2)
    string(call["model"], f"{path}.call.model")
    string(call["phase"], f"{path}.call.phase", PHASES | {RETIREMENT, FAST})
    string(call["provider"], f"{path}.call.provider", PROVIDERS)
    setting = keys(call["setting"], f"{path}.call.setting", ("label", "provider"))
    string(setting["label"], f"{path}.call.setting.label")
    if setting["provider"] != call["provider"]:
        raise Refused(f"{path}.call.setting is for another provider")
    return (call["provider"], call["model"], setting["label"], call["phase"], call["input"]), ident["attempt"]


def parse_phase(value, path, phase):
    result = keys(
        value, path, ("setting", "phase", "inputs", "perInputMs", "memoAdapted", "physicalAttempts"),
        ("errorClass", "requestsMatchedSetting"))
    string(result["setting"], f"{path}.setting")
    if result["phase"] != phase:
        raise Refused(f"{path}.phase is not {phase}")
    for index, item in enumerate(array(result["inputs"], f"{path}.inputs")):
        integer(item, f"{path}.inputs[{index}]", 0, 2)
    for index, item in enumerate(array(result["perInputMs"], f"{path}.perInputMs")):
        integer(item, f"{path}.perInputMs[{index}]")
    if len(result["perInputMs"]) > len(result["inputs"]):
        raise Refused(f"{path} has more timings than inputs")
    if "errorClass" in result:
        string(result["errorClass"], f"{path}.errorClass", ERROR_CLASSES)
    boolean(result["memoAdapted"], f"{path}.memoAdapted")
    if phase == "fallback":
        if "requestsMatchedSetting" in result:
            raise Refused(f"{path}.requestsMatchedSetting is set on a fallback phase")
    else:
        boolean(result.get("requestsMatchedSetting"), f"{path}.requestsMatchedSetting")
    integer(result["physicalAttempts"], f"{path}.physicalAttempts")
    completed = "errorClass" not in result and len(result["perInputMs"]) == len(result["inputs"])
    if not completed and "errorClass" not in result:
        raise Refused(f"{path} stopped early without a failure class")
    return result, completed


def parse_receipt(data):
    receipt = keys(load_json(data, "receipt"), "receipt", (
        "schema", "provenance", "observedAt", "list", "inputs", "outcome", "providers", "calls",
        "physicalRequests", "logicalCalls", "physicalExchanges", "unrecordedExchanges", "refusals",
        "publicationReady"), ("fastProbes",))
    schema = integer(receipt["schema"], "receipt.schema", 1)
    if schema not in RECEIPT_SCHEMAS:
        raise Refused("receipt.schema is not supported")
    if (schema == 3) != ("fastProbes" in receipt):
        raise Refused("receipt.fastProbes is present only in schema 3")
    provenance = keys(receipt["provenance"], "receipt.provenance", (), CONTEXT_FIELDS)
    for field in CONTEXT_FIELDS:
        if field not in provenance:
            raise Refused(f"receipt.provenance.{field} is missing")
        string(provenance[field], f"receipt.provenance.{field}")
    observed = instant(receipt["observedAt"], "receipt.observedAt")
    listed = keys(receipt["list"], "receipt.list", ("updated", "revision", "sha256"))
    day(listed["updated"], "receipt.list.updated")
    string(listed["revision"], "receipt.list.revision")
    sha256_hex(listed["sha256"], "receipt.list.sha256")
    inputs = array(receipt["inputs"], "receipt.inputs")
    if [keys(item, f"receipt.inputs[{index}]", ("id", "sha256")).get("id")
            for index, item in enumerate(inputs)] != list(INPUT_IDS):
        raise Refused("receipt.inputs are not the three fixed dictations")
    for index, item in enumerate(inputs):
        sha256_hex(item["sha256"], f"receipt.inputs[{index}].sha256")
    string(receipt["outcome"], "receipt.outcome", OUTCOMES)
    if boolean(receipt["publicationReady"], "receipt.publicationReady"):
        raise Refused("receipt.publicationReady is set; the instrument never claims readiness")
    for field in ("logicalCalls", "physicalExchanges", "unrecordedExchanges", "refusals"):
        integer(receipt[field], f"receipt.{field}")

    calls = {}
    echoes = {}
    for index, record in enumerate(array(receipt["calls"], "receipt.calls")):
        path = f"receipt.calls[{index}]"
        keys(record, path, ("id", "outcome"), ("usage", "fastEcho"))
        call, attempt = parse_call_id(record["id"], f"{path}.id")
        if "fastEcho" in record:
            if call[3] != FAST:
                raise Refused(f"{path}.fastEcho is on an exchange that did not ask for the fast lane")
            echoes[(call, attempt)] = string(record["fastEcho"], f"{path}.fastEcho", FAST_ECHOES)
        outcome = record["outcome"]
        if outcome == {"noReply": {}}:
            status = None
        else:
            replied = keys(outcome, f"{path}.outcome", ("replied",))["replied"]
            status = integer(keys(replied, f"{path}.outcome.replied", ("status",))["status"],
                             f"{path}.outcome.replied.status", 0, 999)
        if (call, attempt) in calls:
            raise Refused(f"{path} repeats an exchange")
        calls[(call, attempt)] = status
    physical = {}
    fast_requested = {}
    for index, item in enumerate(array(receipt["physicalRequests"], "receipt.physicalRequests")):
        path = f"receipt.physicalRequests[{index}]"
        keys(item, path, ("id", "sentOpenAIParams"), ("fastRequested",))
        call, attempt = parse_call_id(item["id"], f"{path}.id")
        if (call[3] == FAST) != ("fastRequested" in item):
            raise Refused(f"{path}.fastRequested is present only on a fast probe")
        if "fastRequested" in item:
            fast_requested[(call, attempt)] = boolean(item["fastRequested"], f"{path}.fastRequested")
        params = array(item["sentOpenAIParams"], f"{path}.sentOpenAIParams")
        for p_index, param in enumerate(params):
            string(param, f"{path}.sentOpenAIParams[{p_index}]", {"temperature", "reasoning_effort"})
        if (call, attempt) in physical:
            raise Refused(f"{path} repeats an exchange")
        physical[(call, attempt)] = sorted(params)
    if receipt["physicalExchanges"] != len(physical):
        raise Refused("receipt.physicalExchanges does not match physicalRequests")
    if len(physical) != len(calls) + receipt["unrecordedExchanges"] or not set(calls) <= set(physical):
        raise Refused("receipt.calls and physicalRequests do not reconcile")
    if schema == 1 and any(call[3] == RETIREMENT for call, _ in physical):
        raise Refused("receipt schema 1 has no retirement phase")
    if schema < 3 and any(call[3] == FAST for call, _ in physical):
        raise Refused("receipt schemas 1 and 2 have no fast phase")
    probes = {}
    for index, item in enumerate(array(receipt.get("fastProbes", []), "receipt.fastProbes")):
        path = f"receipt.fastProbes[{index}]"
        keys(item, path, ("provider", "id", "verdict"))
        pair = (string(item["provider"], f"{path}.provider", FAST_PROVIDERS),
                string(item["id"], f"{path}.id"))
        if pair in probes:
            raise Refused(f"{path} repeats a model")
        probes[pair] = string(item["verdict"], f"{path}.verdict", FAST_VERDICTS)
    if receipt["logicalCalls"] < len({call for call, _ in physical}):
        raise Refused("receipt.logicalCalls is below the calls that sent requests")

    providers = array(receipt["providers"], "receipt.providers")
    if [item.get("provider") if isinstance(item, dict) else None for item in providers] != list(PROVIDERS):
        raise Refused("receipt.providers are not openAI, claude, gemini in order")
    parsed = {}
    for item in providers:
        provider = item["provider"]
        path = f"receipt.providers.{provider}"
        keys(item, path, ("provider", "catalog", "identityCount", "excludedModels", "excluded",
                          "dispositions", "candidates"), ("catalogFailure",))
        complete = string(item["catalog"], f"{path}.catalog", {"complete", "failed"}) == "complete"
        integer(item["identityCount"], f"{path}.identityCount")
        if complete == ("catalogFailure" in item):
            raise Refused(f"{path}.catalogFailure does not match the catalog state")
        if not complete:
            string(item["catalogFailure"], f"{path}.catalogFailure", ERROR_CLASSES)
            if item["candidates"]:
                raise Refused(f"{path} has evidence from a failed catalog")
        candidates = [parse_candidate(c, f"{path}.candidates[{i}]", provider)
                      for i, c in enumerate(array(item["candidates"], f"{path}.candidates"))]
        if len({c["id"] for c in candidates}) != len(candidates):
            raise Refused(f"{path}.candidates repeat an id")
        # Every catalog identity: eligible ids carry a disposition, the rest are excluded. A
        # schema-2 hide reads this population, so it must account for every identity.
        dispositions = item["dispositions"]
        excluded = array(item["excludedModels"], f"{path}.excludedModels")
        if not isinstance(dispositions, dict) or not all(isinstance(e, dict) for e in excluded):
            raise Refused(f"{path} catalog identities are malformed")
        listed = list(dispositions) + [e.get("id") for e in excluded]
        if not all(isinstance(i, str) and i for i in listed):
            raise Refused(f"{path} catalog identities are malformed")
        identities = set(listed)
        # One entry per identity, no overlap, and every tested candidate is a selected one.
        if schema >= 2 and complete and (len(listed) != len(identities) or len(listed) != item[
                "identityCount"] or any(dispositions.get(c["id"]) != "selected" for c in candidates)):
            raise Refused(f"{path} catalog identities do not match identityCount or list an identity twice")
        parsed[provider] = {"complete": complete, "candidates": candidates,
                            "identities": identities}

    failed = any(not p["complete"] for p in parsed.values()) or receipt["refusals"] > 0
    unfinished = any(c["outcome"] not in ("pass", "passViaSearch")
                     for p in parsed.values() for c in p["candidates"])
    proposes = any("row" in c for p in parsed.values() for c in p["candidates"])
    expected = ("failure" if failed else "partial" if unfinished
                else "success" if proposes else "nochange")
    # Schema 2: a qualifying hide can also make `success`, and qualification needs the
    # recorded base, so `plan` checks the outcome once the receipt is bound to it.
    if schema == 1 and receipt["outcome"] != expected:
        raise Refused("receipt.outcome contradicts its own evidence")
    return {"raw": receipt, "observed": observed, "providers": parsed, "calls": calls,
            "physical": physical, "deferred": schema >= 2 and (failed, unfinished),
            "echoes": echoes, "fastRequested": fast_requested, "fastProbes": probes}


def parse_candidate(value, path, provider):
    candidate = keys(value, path, ("id", "outcome", "passViaAdaptation", "perInputMs"), (
        "setting", "errorClass", "medianMs", "sourceDate", "resolvesTheSame", "row", "fallback",
        "search", "resolution"))
    string(candidate["id"], f"{path}.id")
    outcome = string(candidate["outcome"], f"{path}.outcome",
                     {"pass", "passViaSearch", "fail", "notTried"})
    boolean(candidate["passViaAdaptation"], f"{path}.passViaAdaptation")
    if "errorClass" in candidate:
        string(candidate["errorClass"], f"{path}.errorClass", ERROR_CLASSES)
    if outcome in ("fail", "notTried") and "row" in candidate:
        raise Refused(f"{path} carries a row without a pass")
    if outcome in ("pass", "passViaSearch") and "row" not in candidate:
        raise Refused(f"{path} passed without a row")
    return candidate


# MARK: - Evidence for one addition


def last_reply(receipt, call):
    """The status of the last recorded exchange of a logical call, or None."""
    attempts = sorted(a for (c, a) in receipt["calls"] if c == call)
    return receipt["calls"][(call, attempts[-1])] if attempts else None


# The classes after which the Swift search tries the next alternative (`searchContinues`).
CONTINUE_CLASSES = {"requestRejected", "unusableOutput"}


def middle(values):
    """The Swift median (`LiveSweepSupport.medianMs`): the middle of the sorted values."""
    return sorted(values)[len(values) // 2] if values else None


def phase_keys(receipt, provider, model):
    """Every (setting, phase) this model sent requests for."""
    return {(c[2], c[3]) for (c, _) in receipt["physical"] if c[:2] == (provider, model)}


def verify_phase(receipt, provider, model, phase, completed):
    """Bind one phase record to the exchanges the ledger recorded for it: which inputs sent
    requests, how each ended, how many physical requests there were and what they carried."""
    label, name = phase["setting"], phase["phase"]
    where = f"{provider}/{model} {name} {label}"
    done = len(phase["perInputMs"])
    tried = phase["inputs"] if completed else phase["inputs"][:done + 1]
    error = phase.get("errorClass")
    recorded = sorted({c[4] for (c, _) in receipt["physical"]
                       if c[:4] == (provider, model, label, name)})
    # A returned-but-unusable output already contributed its timing (Swift times a reply
    # before judging it, CloudModelRoutineSearch.swift `runPhase`); a connector-thrown
    # unusable output did not.
    if not completed and error == "unusableOutput" and done > 0 \
            and recorded == sorted(phase["inputs"][:done]):
        tried = phase["inputs"][:done]
    allowed = [sorted(tried)]
    if error == "harnessRefused":
        # A refusal can stop an input before its first request is sent.
        allowed.append(sorted(tried[:-1]))
    if recorded not in allowed:
        raise Refused(f"{where} exchanges do not match the inputs it tried")
    for index in tried[:done]:
        status = last_reply(receipt, (provider, model, label, name, index))
        if status is None or not 200 <= status <= 299:
            raise Refused(f"{where} input {index} has no successful reply")
    if not completed and error in CONTINUE_CLASSES:
        status = last_reply(receipt, (provider, model, label, name, tried[-1]))
        if status is None:
            raise Refused(f"{where} failure has no reply")
        if (error == "unusableOutput") != (200 <= status <= 299):
            raise Refused(f"{where} failure class does not match its reply")
    sent = [params for (c, _), params in receipt["physical"].items()
            if c[:4] == (provider, model, label, name)]
    if len(sent) != phase["physicalAttempts"]:
        raise Refused(f"{where} physical attempts do not reconcile")
    if provider == "openAI":
        mismatched = any(p != openai_params(label) for p in sent)
        if phase["memoAdapted"] and not mismatched:
            raise Refused(f"{where} claims a parameter strip its requests do not show")
        if name == "fallback":
            if mismatched and not phase["memoAdapted"]:
                raise Refused(f"{where} sent a request outside its setting")
        elif phase["requestsMatchedSetting"] == mismatched:
            raise Refused(f"{where} request match flag contradicts its requests")
    elif phase["memoAdapted"] or (name != "fallback" and phase["requestsMatchedSetting"] is not True):
        raise Refused(f"{where} reports an adaptation this provider cannot make")


def proves(phase, completed):
    return completed and not phase["memoAdapted"] and phase.get("requestsMatchedSetting") is True


def check_median(where, row, timings):
    expected = middle(timings)
    in_range = expected is not None and \
        validate_list.MEDIAN_POLISH_MS[0] <= expected <= validate_list.MEDIAN_POLISH_MS[1]
    if row.get("medianPolishMs") != (expected if in_range else None):
        raise Refused(f"{where} median is not its measured median")


def addition_row(provider, candidate, receipt, base_ids):
    model = candidate["id"]
    where = f"{provider}/{model}"
    if (provider, model) in base_ids:
        raise Refused(f"{where} is already in the recorded base list")
    row = candidate["row"]
    try:
        validate_list.validate_row(row, where)
    except validate_list.Invalid as error:
        raise Refused(f"{where} row is invalid: {error}")
    if row["provider"] != provider or row["id"] != model:
        raise Refused(f"{where} row names another model")
    if row["recommended"] or row["hidden"] or "hiddenReason" in row or "displayName" in row \
            or "fastMode" in row:
        raise Refused(f"{where} row is not a plain new row")
    if "released" in row:
        if "sourceDate" not in candidate or \
                utc_day(instant(candidate["sourceDate"], f"{where}.sourceDate")) != row["released"]:
            raise Refused(f"{where} released day is not the provider's own date")
    if candidate.get("resolvesTheSame") is not True:
        raise Refused(f"{where} has no resolution check")
    fallback_label = string(candidate.get("setting"), f"{where}.setting")
    if "fallback" not in candidate:
        raise Refused(f"{where} has no fallback phase")
    fallback, fallback_done = parse_phase(candidate["fallback"], f"{where}.fallback", "fallback")
    if fallback["setting"] != fallback_label or fallback["inputs"] != [0, 1, 2]:
        raise Refused(f"{where} fallback phase is not the three fixed dictations")

    resolution = array(candidate.get("resolution"), f"{where}.resolution")
    if len(resolution) != 3:
        raise Refused(f"{where}.resolution does not cover the id and its dated spellings")
    spellings = []
    for index, item in enumerate(resolution):
        path = f"{where}.resolution[{index}]"
        keys(item, path, ("id", "before", "after"))
        spellings.append(string(item["id"], f"{path}.id"))
        for side in ("before", "after"):
            keys(item[side], f"{path}.{side}", ("supportsChatCompletions", "allowsFileBatch"),
                 ("setting",))
            boolean(item[side]["supportsChatCompletions"], f"{path}.{side}.supportsChatCompletions")
            boolean(item[side]["allowsFileBatch"], f"{path}.{side}.allowsFileBatch")
        if item["before"]["supportsChatCompletions"] != item["after"]["supportsChatCompletions"] \
                or item["before"]["allowsFileBatch"] != item["after"]["allowsFileBatch"]:
            raise Refused(f"{path} changes chat eligibility or file batching")
    if spellings[0] != model or len(set(spellings)) != 3 or \
            not all(s.startswith(model + "-") for s in spellings[1:]):
        raise Refused(f"{where}.resolution does not cover the id and its dated spellings")
    base = resolution[0]["before"]
    if row["supportsChatCompletions"] != base["supportsChatCompletions"] or \
            row["allowsFileBatch"] != base["allowsFileBatch"]:
        raise Refused(f"{where} row changes the fallback's chat eligibility or file batching")
    if base.get("setting") != fallback_label:
        raise Refused(f"{where} fallback setting is not what the captured list resolves")
    label = request_label(provider, row["request"])

    if candidate["outcome"] == "pass":
        if "errorClass" in candidate or "search" in candidate or not fallback_done:
            raise Refused(f"{where} pass without three fallback successes")
        if candidate["perInputMs"] != fallback["perInputMs"] or \
                candidate["passViaAdaptation"] != fallback["memoAdapted"]:
            raise Refused(f"{where} summary disagrees with its fallback phase")
        if label != fallback_label or any(
                r["before"].get("setting") != fallback_label or r["after"].get("setting") != fallback_label
                for r in resolution):
            raise Refused(f"{where} fallback row does not resolve the unchanged fallback")
        verify_phase(receipt, provider, model, fallback, fallback_done)
        if phase_keys(receipt, provider, model) != {(fallback_label, "fallback")}:
            raise Refused(f"{where} sent requests its phases do not describe")
        check_median(where, row, fallback["perInputMs"])
        return row, {"op": "add", "provider": provider, "id": model, "setting": label,
                     "via": "fallbackAdapted" if fallback["memoAdapted"] else "fallback"}

    # passViaSearch
    if candidate.get("errorClass") != "requestRejected" or fallback.get("errorClass") != "requestRejected" \
            or fallback_done or candidate["perInputMs"] != fallback["perInputMs"]:
        raise Refused(f"{where} search without a rejected fallback")
    verify_phase(receipt, provider, model, fallback, fallback_done)
    described = {(fallback_label, "fallback")}
    search = keys(candidate.get("search"), f"{where}.search", (
        "trigger", "fallbackSetting", "alternatives", "attempts", "outcome"),
        ("interruption", "chosenSetting", "issueIntent"))
    if search["trigger"] != "requestRejected" or search["fallbackSetting"] != fallback_label or \
            search["outcome"] != "passed" or "interruption" in search or "issueIntent" in search:
        raise Refused(f"{where} search did not pass")
    alternatives = array(search["alternatives"], f"{where}.search.alternatives")
    if not alternatives or len(set(alternatives)) != len(alternatives) or fallback_label in alternatives \
            or not all(isinstance(a, str) and a.startswith(provider + ":") for a in alternatives):
        raise Refused(f"{where} search alternatives are not a valid menu")
    attempts = array(search["attempts"], f"{where}.search.attempts")
    if not attempts or [a.get("setting") if isinstance(a, dict) else None for a in attempts] \
            != alternatives[:len(attempts)]:
        raise Refused(f"{where} search did not follow its menu order")
    chosen = string(search.get("chosenSetting"), f"{where}.search.chosenSetting")
    for index, attempt in enumerate(attempts):
        path = f"{where}.search.attempts[{index}]"
        keys(attempt, path, ("setting", "request", "screening", "qualified"), ("confirmation",))
        try:
            validate_list.validate_request(attempt["request"], provider, f"{path}.request")
        except validate_list.Invalid:
            raise Refused(f"{path}.request is invalid")
        if request_label(provider, attempt["request"]) != attempt["setting"]:
            raise Refused(f"{path}.request is not its setting")
        last = index == len(attempts) - 1
        if boolean(attempt["qualified"], f"{path}.qualified") != last:
            raise Refused(f"{where} search qualified a setting that is not the last tried")
        described.add((attempt["setting"], "screening"))
        if "confirmation" in attempt:
            described.add((attempt["setting"], "confirmation"))
        if last:
            continue
        # An earlier attempt must have failed in a way the search continues after.
        screening, screened = parse_phase(attempt["screening"], f"{path}.screening", "screening")
        if screening["setting"] != attempt["setting"] or screening["inputs"] != [0]:
            raise Refused(f"{path}.screening is not one screening of its setting")
        verify_phase(receipt, provider, model, screening, screened)
        ended = screening
        if proves(screening, screened):
            if "confirmation" not in attempt:
                raise Refused(f"{path} passed screening but was not confirmed")
            confirmation, confirmed = parse_phase(
                attempt["confirmation"], f"{path}.confirmation", "confirmation")
            if confirmation["setting"] != attempt["setting"] or confirmation["inputs"] != [0, 1, 2]:
                raise Refused(f"{path}.confirmation is not three confirmations of its setting")
            verify_phase(receipt, provider, model, confirmation, confirmed)
            if proves(confirmation, confirmed):
                raise Refused(f"{where} search continued after a setting that qualified")
            ended, screened = confirmation, confirmed
        elif "confirmation" in attempt:
            raise Refused(f"{path} was confirmed without passing screening")
        if not screened and ended.get("errorClass") not in CONTINUE_CLASSES:
            raise Refused(f"{where} search continued after a failure that stops it")
    winner = attempts[-1]
    if winner["setting"] != chosen or label != chosen:
        raise Refused(f"{where} row is not the chosen setting")
    screening, screened = parse_phase(winner["screening"], f"{where}.screening", "screening")
    if "confirmation" not in winner:
        raise Refused(f"{where} chosen setting has no confirmation")
    confirmation, confirmed = parse_phase(winner["confirmation"], f"{where}.confirmation", "confirmation")
    for phase, done, inputs in ((screening, screened, [0]), (confirmation, confirmed, [0, 1, 2])):
        if not done or phase["inputs"] != inputs or phase["setting"] != chosen or \
                phase["memoAdapted"] or phase["requestsMatchedSetting"] is not True:
            raise Refused(f"{where} chosen setting did not prove itself without adaptation")
    verify_phase(receipt, provider, model, screening, screened)
    verify_phase(receipt, provider, model, confirmation, confirmed)
    if phase_keys(receipt, provider, model) != described:
        raise Refused(f"{where} sent requests its phases do not describe")
    check_median(where, row, confirmation["perInputMs"])
    if any(r["after"].get("setting") != chosen for r in resolution):
        raise Refused(f"{where} proposed list does not resolve the chosen setting")
    return row, {"op": "add", "provider": provider, "id": model, "setting": chosen, "via": "search"}


# MARK: - Evidence for one hide (#5339)


def retirement_hides(receipt, base):
    """The hides this receipt's retirement probes permit, as (row index, summary). A probe
    the Swift run cannot produce refuses; an ordinary non-qualifying reply hides nothing."""
    probed = sorted({c[:2] for (c, _) in receipt["physical"] if c[3] == RETIREMENT})
    rows = {(r["provider"], r["id"]): i for i, r in enumerate(base["models"])}
    hides = []
    for provider in PROVIDERS:
        if sum(p == provider for p, _ in probed) > RETIREMENT_PAIRS:
            raise Refused(f"receipt.providers.{provider} probes more than {RETIREMENT_PAIRS} retirements")
    for provider, model in probed:
        where = f"{provider}/{model} retirement"
        if not receipt["providers"][provider]["complete"]:
            raise Refused(f"{where} has evidence from a failed catalog")
        ids = {r["id"] for r in base["models"] if r["provider"] == provider}
        if any(model in listed_rows(i, ids) for i in receipt["providers"][provider]["identities"]):
            raise Refused(f"{where} is a model the recorded catalog still lists")
        if (provider, model) not in rows or base["models"][rows[(provider, model)]]["hidden"]:
            raise Refused(f"{where} is not a visible row of the recorded base list")
        row = base["models"][rows[(provider, model)]]
        label = request_label(provider, row["request"])
        sent = [(c, a) for (c, a) in receipt["physical"] if c[:2] == (provider, model)]
        if any(c[3] == RETIREMENT and (c[2], c[4]) != (label, 0) for c, _ in sent):
            raise Refused(f"{where} is not input 0 with the listed setting")
        # Exactly one exchange for this model in the whole run, and it is the probe's.
        if len(sent) != 1 or sent[0][1] != 1 or sent[0][0][3] != RETIREMENT:
            continue
        if receipt["calls"].get(sent[0]) != 404:
            continue
        if provider == "openAI" and (not row["supportsChatCompletions"]
                                     or receipt["physical"][sent[0]] != openai_params(label)):
            continue
        hides.append((rows[(provider, model)], {"op": "hide", "provider": provider, "id": model}))
    return hides


# MARK: - Evidence for one fast-mode change (#5393)


def fast_verdict(provider, status, echo):
    """The one verdict rule, shared with the Swift run (`CloudModelRoutine.fastVerdict`): `fast`
    when the reply says the fast lane answered, `notFast` only on an explicit refusal, and
    `unknown` for everything else (a standard-lane echo included, which OpenAI also returns when
    it downgrades a fast request under load), which changes nothing."""
    if status == 200 and echo in FAST_SERVED[provider]:
        return "fast"
    if status == 400 and echo == "refused":
        return "notFast"
    return "unknown"


def fast_changes(receipt, base):
    """The fast-mode changes this receipt's fast probes permit, as (row index, flag, summary).
    A probe the Swift run cannot produce refuses; an inconclusive reply changes nothing."""
    probed = sorted({c[:2] for (c, _) in receipt["physical"] if c[3] == FAST})
    if probed != sorted(receipt["fastProbes"]):
        raise Refused("receipt.fastProbes do not match the fast probes sent")
    rows = {(r["provider"], r["id"]): i for i, r in enumerate(base["models"])}
    changes = []
    for provider in PROVIDERS:
        if sum(p == provider for p, _ in probed) > FAST_PAIRS:
            raise Refused(f"receipt.providers.{provider} probes more than {FAST_PAIRS} fast lanes")
    for provider, model in probed:
        where = f"{provider}/{model} fast"
        if provider not in FAST_PROVIDERS:
            raise Refused(f"{where} is for a provider with no fast lane")
        if not receipt["providers"][provider]["complete"]:
            raise Refused(f"{where} has evidence from a failed catalog")
        if (provider, model) not in rows:
            raise Refused(f"{where} is not a row of the recorded base list")
        row = base["models"][rows[(provider, model)]]
        if row["hidden"] or (provider == "openAI" and not row["supportsChatCompletions"]):
            raise Refused(f"{where} is not a visible row that can ask for the fast lane")
        ids = {r["id"] for r in base["models"] if r["provider"] == provider}
        if not any(model in listed_rows(i, ids) for i in receipt["providers"][provider]["identities"]):
            raise Refused(f"{where} is a model the recorded catalog no longer lists")
        label = request_label(provider, row["request"])
        sent = [(c, a) for (c, a) in receipt["physical"] if c[:2] == (provider, model) and c[3] == FAST]
        if len(sent) != 1 or sent[0][1] != 1 or (sent[0][0][2], sent[0][0][4]) != (label, 0):
            raise Refused(f"{where} is not one send of input 0 with the listed setting")
        if receipt["fastRequested"].get(sent[0]) is not True:
            raise Refused(f"{where} request did not ask for the fast lane")
        status = receipt["calls"].get(sent[0])
        echo = receipt["echoes"].get(sent[0])
        if (status is None) != (echo is None):
            raise Refused(f"{where} reply and its fast-lane reading disagree")
        verdict = fast_verdict(provider, status, echo)
        if receipt["fastProbes"][(provider, model)] != verdict:
            raise Refused(f"{where} verdict is not what its reply shows")
        flag = {"fast": True, "notFast": False}.get(verdict)
        if flag is None or flag == bool(row.get("fastMode")):
            continue
        changes.append((rows[(provider, model)], flag,
                        {"op": "fastMode", "provider": provider, "id": model, "fastMode": flag}))
    return changes


def without_date(model_id):
    """`ProviderModelID.withoutDateSnapshot`: the id less a real trailing date, dashed first."""
    for pattern in (r"(.+)-([0-9]{4})-([0-9]{2})-([0-9]{2})", r"(.+)-([0-9]{4})([0-9]{2})([0-9]{2})"):
        match = re.fullmatch(pattern, model_id)
        try:
            if match and 2000 <= int(match[2]) <= 2099 and datetime.date(*map(int, match.groups()[1:])):
                return match[1]
        except ValueError:
            pass
    return None


def listed_rows(identity, ids):
    """The rows `CloudModelRoutinePolicy.absentListed` counts present for one catalog identity:
    `listedRow` (exact row first, else its dated base) of the identity and of its dated base."""
    def listed(name):
        return name if name in ids else without_date(name) if name else None
    name = str(identity).lower()
    found = {listed(name), listed(without_date(name))}
    return {row for row in found if row in ids}


def hidden_row(row, provider, observed):
    hidden = dict(row, recommended=False, hidden=True, hiddenReason=(
        f"{PROVIDER_NAMES[provider]} no longer offers this model (checked {utc_day(observed)})."))
    return canonical_row(hidden)


ROW_ORDER = ("provider", "id", "released", "recommended", "hidden", "hiddenReason", "displayName",
             "request", "supportsChatCompletions", "allowsFileBatch", "medianPolishMs", "fastMode")


def canonical_row(row):
    return {key: row[key] for key in ROW_ORDER if key in row}


# MARK: - The permission engine


def encode_list(document):
    return (json.dumps(document, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


def plan(base_bytes, receipt, context, receipt_sha, legacy=False):
    """Everything this evidence permits against the recorded base. Pure: no reads, no writes.
    Returns (list bytes, result object). `legacy`: the base is the schema-1 list of a commit
    from before #5393; the proposal keeps that schema, and a schema-3 receipt is refused."""
    raw = receipt["raw"]
    provenance = raw["provenance"]
    for field in CONTEXT_FIELDS:
        if provenance[field] != context[field]:
            raise Refused(f"receipt.provenance.{field} does not match the caller's context")
    if context["receiptSHA256"] != receipt_sha:
        raise Refused("receipt bytes do not match the caller's receipt hash")
    if sha256(base_bytes) != raw["list"]["sha256"]:
        raise Refused("the recorded base list is not the list the run measured")
    if legacy and raw["schema"] >= 3:
        raise Refused("a schema-3 receipt was measured against a schema-1 list")
    try:
        validate_list.validate_bytes(as_schema_2(base_bytes) if legacy else base_bytes)
    except validate_list.Invalid as error:
        raise Refused(f"the recorded base list is invalid: {error}")
    base = json.loads(base_bytes.decode("utf-8"))
    if encode_list(base) != base_bytes:
        raise Refused("the recorded base list is not in the canonical two-space form")
    if base["updated"] != raw["list"]["updated"]:
        raise Refused("the recorded base list date does not match the receipt")

    observed = receipt["observed"]
    rows = {(r["provider"], r["id"]): index for index, r in enumerate(base["models"])}
    additions = []
    instrument = raw["outcome"]
    for provider in PROVIDERS:
        for candidate in receipt["providers"][provider]["candidates"]:
            if candidate["outcome"] in ("pass", "passViaSearch"):
                additions.append(addition_row(provider, candidate, receipt, rows))

    hides = retirement_hides(receipt, base)
    fast = fast_changes(receipt, base)
    if receipt["deferred"]:
        failed, unfinished = receipt["deferred"]
        if instrument != ("failure" if failed else "partial" if unfinished
                          else "success" if additions or hides or fast else "nochange"):
            raise Refused("receipt.outcome contradicts its own evidence")

    if instrument == "failure":
        result_ops, document = [], base
    else:
        document = copy.deepcopy(base)
        result_ops = []
        for index, summary in hides:
            document["models"][index] = hidden_row(
                document["models"][index], summary["provider"], observed)
            result_ops.append(summary)
        for index, flag, summary in fast:
            row = dict(document["models"][index])
            if flag:
                row["fastMode"] = True
            else:
                row.pop("fastMode", None)
            document["models"][index] = canonical_row(row)
            result_ops.append(summary)
        for row, summary in additions:
            document["models"].append(canonical_row(row))
            result_ops.append(summary)
        if result_ops:
            document["updated"] = max(base["updated"], utc_day(observed))

    output = encode_list(document) if result_ops else base_bytes
    try:
        validate_list.validate_bytes(as_schema_2(output) if legacy else output)
    except validate_list.Invalid as error:
        raise Refused(f"the proposed list is invalid: {error}")
    final = instrument if instrument in ("failure", "partial") else (
        "success" if result_ops else "nochange")
    result = {
        "schema": RESULT_SCHEMA,
        "receiptSHA256": receipt_sha,
        "context": {field: context[field] for field in CONTEXT_FIELDS},
        "recordedBase": {"commit": context["sourceSHA"], "listSHA256": sha256(base_bytes)},
        "instrumentOutcome": instrument,
        "outcome": final,
        "proposal": bool(result_ops),
        # A proposal is only ever proposed here; merge and publication are recorded later.
        "proposalStatus": "proposed" if result_ops else "none",
        "updated": document["updated"] if result_ops else None,
        "listSHA256": sha256(output),
        "operations": result_ops,
    }
    return output, result


def encode_result(result):
    return (json.dumps(result, indent=2, sort_keys=True) + "\n").encode("utf-8")


# MARK: - Git and files


def git_commit(repo, revision):
    done = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet",
                           f"{revision}^{{commit}}"], capture_output=True)
    commit = done.stdout.decode().strip()
    if done.returncode != 0 or not COMMIT_RE.fullmatch(commit):
        raise Refused(f"revision {revision!r} is not a commit in this repository")
    return commit


def git_file(repo, commit, path):
    done = subprocess.run(["git", "-C", str(repo), "show", f"{commit}:{path}"], capture_output=True)
    if done.returncode != 0:
        raise Refused(f"{path} cannot be read at {commit[:12]}")
    return done.stdout


def read_file(path, label):
    try:
        return Path(path).read_bytes()
    except OSError:
        raise Refused(f"{label} cannot be read")


def derived_v1(v2_bytes):
    try:
        return validate_list.derive_v1(v2_bytes)
    except validate_list.Invalid as error:
        raise Refused(f"the schema-1 copy cannot be derived: {error}")


def git_has(repo, commit, path):
    done = subprocess.run(["git", "-C", str(repo), "ls-tree", "--name-only", commit, "--", path],
                          capture_output=True)
    if done.returncode != 0:
        raise Refused(f"the tree at {commit[:12]} cannot be read")
    return bool(done.stdout.strip())


def as_schema_2(v1_bytes):
    """A schema-1 list read as schema 2, for validation only: the schemas differ by `fastMode`."""
    try:
        document = json.loads(v1_bytes.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise Refused("the recorded base list is not JSON")
    if not isinstance(document, dict) or document.get("schema") != 1:
        raise Refused("the recorded base list is not a schema-1 list")
    return validate_list.canonical_bytes(dict(document, schema=2))


def list_pair(repo, commit):
    """(list bytes, legacy) at `commit`. From #5393: the schema-2 list, refused unless its bundled
    copy is byte-identical and its schema-1 copy is the derived one. Before #5393 (no schema-2
    list in the tree): the schema-1 list, refused unless its old bundled copy is byte-identical."""
    if not git_has(repo, commit, PUBLIC):
        public, bundled = git_file(repo, commit, PUBLIC_V1), git_file(repo, commit, LEGACY_BUNDLED)
        if public != bundled:
            raise Refused(f"the two list copies differ at {commit[:12]}")
        return public, True
    public, bundled = git_file(repo, commit, PUBLIC), git_file(repo, commit, BUNDLED)
    if public != bundled:
        raise Refused(f"the two list copies differ at {commit[:12]}")
    if git_file(repo, commit, PUBLIC_V1) != derived_v1(public):
        raise Refused(f"the schema-1 list is not derived from the schema-2 list at {commit[:12]}")
    return public, False


def evaluate(args):
    receipt_bytes = read_file(args.receipt, "receipt")
    context = parse_context(read_file(args.context, "context"))
    receipt = parse_receipt(receipt_bytes)
    commit = git_commit(args.repo, args.base)
    if commit != context["sourceSHA"]:
        raise Refused("--base is not the commit the run measured")
    base_bytes, legacy = list_pair(args.repo, commit)
    output, result = plan(base_bytes, receipt, context, sha256(receipt_bytes), legacy)
    return output, result, legacy


def write_atomically(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    staging = path.with_name(f".{path.name}.staging")
    staging.write_bytes(data)
    os.replace(staging, path)
    if path.read_bytes() != data:
        raise Refused(f"{path.name} did not read back as written")


def generate(args):
    output, result, legacy = evaluate(args)
    if result["proposal"]:
        root = Path(args.output_root)
        if legacy:  # the two files a run from before #5393 proposed, as it proposed them
            for relative in (PUBLIC_V1, LEGACY_BUNDLED):
                write_atomically(root / relative, output)
        else:
            for relative in (PUBLIC, BUNDLED):
                write_atomically(root / relative, output)
            write_atomically(root / PUBLIC_V1, derived_v1(output))
    # The result is written last: it exists only once both list copies are in place.
    write_atomically(Path(args.result), encode_result(result))
    print(f"{result['outcome']}: {len(result['operations'])} change(s); proposal "
          f"{'written' if result['proposal'] else 'none'}")
    return 0


def describe(expected, current):
    """The first unpermitted difference between the expected and current lists, in words."""
    try:
        expected_doc, current_doc = json.loads(expected), json.loads(current)
    except ValueError:
        return "the current list is not JSON"
    if not isinstance(current_doc, dict) or not isinstance(current_doc.get("models"), list):
        return "the current list is not a list document"
    want = [(r.get("provider"), r.get("id")) for r in expected_doc["models"]]
    have = [(r.get("provider"), r.get("id")) for r in current_doc["models"] if isinstance(r, dict)]
    if set(want) - set(have):
        return "a row the evidence keeps was deleted"
    if set(have) - set(want):
        return "a row was added that the evidence does not permit"
    if want != have:
        return "rows were reordered"
    for row_want, row_have in zip(expected_doc["models"], current_doc["models"]):
        if row_want != row_have:
            return f"row {row_want['provider']}/{row_want['id']} differs from what the evidence permits"
    if expected_doc.get("updated") != current_doc.get("updated"):
        return "the list date differs from the proposal's"
    return "the list bytes differ from the proposal's canonical form"


def check(args):
    output, result, legacy = evaluate(args)
    if legacy:
        raise Refused("the run measured the list from before #5393; run the routine again")
    target = git_commit(args.repo, args.target_base)
    if list_pair(args.repo, target) != list_pair(args.repo, git_commit(args.repo, args.base)):
        raise Refused("the list on the target base changed since the run; run the routine again "
                      "or reconcile by hand")
    root = Path(args.current_root)
    public = read_file(root / PUBLIC, "the current public list")
    bundled = read_file(root / BUNDLED, "the current bundled list")
    if public != bundled:
        raise Refused("the current public and bundled lists are not byte-identical")
    if public != output:
        raise Refused(f"current list refused: {describe(output, public)}")
    if read_file(root / PUBLIC_V1, "the current schema-1 list") != derived_v1(output):
        raise Refused("the current schema-1 list is not the one derived from the proposal")
    if read_file(args.result, "the result") != encode_result(result):
        raise Refused("the result file is not what this evidence produces")
    print(f"ok: {result['outcome']}; {len(result['operations'])} permitted change(s)")
    return 0


def main(argv):
    if argv == ["--self-test"]:
        sys.path.insert(0, str(HERE))
        import propose_test
        return propose_test.run()
    parser = argparse.ArgumentParser(prog="propose.py")
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("generate", "check"):
        command = commands.add_parser(name)
        command.add_argument("--repo", default=str(REPO_ROOT))
        for flag in ("--base", "--receipt", "--context", "--result"):
            command.add_argument(flag, required=True)
        if name == "generate":
            command.add_argument("--output-root", required=True)
        else:
            command.add_argument("--current-root", required=True)
            command.add_argument("--target-base", required=True)
    try:
        args = parser.parse_args(argv)
    except SystemExit as exit_:
        return 2 if exit_.code else 0
    try:
        return generate(args) if args.command == "generate" else check(args)
    except Refused as error:
        print(f"refused: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
