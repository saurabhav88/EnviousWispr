"""Policy 4. Only the reduced evidence below may leave the collector."""
import re
import sys
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "workers/sentry-triage"))
import tik_eligibility as legacy

VERSION = re.compile(r"v(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)", re.ASCII)
SHORT = re.compile(r"ENVIOUSWISPR-[A-Z0-9]+")
# Only recognized source modules may influence labels, never an arbitrary tag.
AREAS = {"EnviousWisprAudio": "recording", "EnviousWisprPipeline": "recording",
         "EnviousWisprASR": "recording", "EnviousWisprTranscribeCpp": "recording",
         "EnviousWisprAppKit": "app-ui", "EnviousWisprLLM": "polish",
         "EnviousWisprPostProcessing": "formatting", "EnviousWisprCore": "recording",
         "EnviousWisprServices": "recording", "EnviousWispr": "app-ui"}
# The Mac executable also contains framework code. Trust only named app types
# when symbolication gives a binary and symbol without a module or source path.
OWNED = {"AudioCaptureManager": "recording", "KernelDictationDriver": "recording",
         "WordCheckRuntime": "custom-words", "CustomWordsExportAction": "custom-words",
         "CustomWordsExportPanel": "custom-words", "CallDetectionCoordinator": "recording",
         "SettingsSearchModel": "app-ui", "SettingsSearchIndex": "app-ui",
         "OverlayScreenResolver": "app-ui", "MenuBarIconAnimator": "app-ui",
         "PermissionsService": "recording", "CalendarAccess": "recording",
         "LaunchOfferDriver": "app-ui", "CenteredRelocationPresenter": "app-ui"}
ERROR_AREA = {"hotkey_registration_failed": "recording", "audio_capture_failed": "recording",
              "asr_failed": "recording", "paste_failed": "paste", "polish_provider_failed": "polish"}


# Reports from this many Sentry identities make a crash or freeze serious.
SERIOUS = legacy.FREEZE_OWN_ISSUE_MIN_PROD_USERS
FREEZES = ("hang", "metric")


def version(tag):
    if not VERSION.fullmatch(tag):
        raise ValueError("Invalid version")
    return tuple(map(int, tag[1:].split(".")))


def frame_area(frame):
    files = [Path(p) for p in (frame.get("filename"), frame.get("absPath")) if p]
    symbol = frame.get("function") or ""
    if (any(p.name == "EnviousWisprApp.swift" for p in files)
            or symbol == "main" or "EnviousWisprApp.$main" in symbol):
        return None
    for p in files:
        if "Sources" in p.parts[:-1]:
            return AREAS.get(p.parts[p.parts.index("Sources") + 1], "recording")
    if Path(frame.get("package") or "").name == "EnviousWispr":
        owner = symbol.split(" in ")[-1].split(".", 1)[0]
        if owner in OWNED:
            return OWNED[owner]
    for module in [frame.get("module"), symbol.split(".", 1)[0]]:
        if module in AREAS:
            return AREAS[module]
    return None


@dataclass(frozen=True)
class Evidence:
    release: str
    kind: str
    events: int
    identities: int
    area: str
    stack: str
    beta: bool = False
    # Crashes and freezes only, over the longer look back: distinct identities
    # across versions, then (version, identities) for each version.
    spread: int = 0
    seen: tuple = ()

    @property
    def people(self):
        return max(self.identities, self.spread)


def app_code(event):
    """Our code is in the visible stack, beyond the two frames every launch shows."""
    return any(isinstance(frame, dict) and legacy._has_app_evidence(frame)
               for entry in event.get("entries") or [] if entry.get("type") == "exception"
               for v in entry["data"]["values"]
               for frame in (v.get("stacktrace") or {}).get("frames") or [])


def reduce_events(events):
    """Split by release and mechanism. Never sum identities across overlapping buckets."""
    buckets = {}
    for raw in events:
        e = legacy._norm_event(raw)
        build = legacy.v2_build(e, e["metrickit"])
        release = "v" + (e["release"] or "").removeprefix("com.enviouswispr.app@")
        valid = VERSION.fullmatch(release)
        reason, _, _ = legacy._freeze_event(raw, None, v2=True)
        if build == "development" or legacy._as_bool(legacy._tag(raw, "synthetic")):
            kind = "dev"
        elif not valid or build != "production":
            kind = "unknown"
        elif reason is None:
            kind = "metric" if e["metrickit"] else "hang"
        elif legacy._v3_crash_signal(raw):
            kind = "crash"
        else:
            kind = "error"
        key = (release if valid else "unknown", kind)
        buckets.setdefault(key, []).append(raw)

    # Most freeze reports of the whole group must show our code. One version, or one
    # odd stack in a system freeze, does not decide it.
    frozen = [e for (_, kind), group in buckets.items() if kind in FREEZES for e in group]
    ours = 2 * sum(map(app_code, frozen)) > len(frozen)
    for (release, kind), group in buckets.items():
        ids = {legacy._freeze_user_key(e) for e in group} - {None}
        area, stack = None, "unclear"
        for e in group:
            for entry in e.get("entries") or []:
                if entry.get("type") != "exception":
                    continue
                for v in entry["data"]["values"]:
                    trace = v.get("stacktrace") or {}
                    if trace.get("framesOmitted"):
                        if not area:
                            stack = "omitted"
                        continue
                    for frame in reversed(trace.get("frames") or []):
                        area = area or frame_area(frame)
        if kind in FREEZES:
            if ours:
                stack = "app"
        elif area:
            stack = "app"
        fallback = ERROR_AREA.get(legacy._tag(group[0], "error.category"), "dev-infra")
        # Verified OS beta build with missing system symbols (#4769).
        beta = all(legacy._tag(e, "os.build") == "26B5091g" for e in group)
        yield Evidence(release, kind, len(group), len(ids), area or fallback, stack, beta)


def decide(e, releases, *, prior=None, fixed="no-fix-found"):
    """prior is a trusted open or closed exact fingerprint. Never reopen mechanically."""
    if e.kind == "dev":
        return "omit"
    if e.kind == "unknown":
        return "review"
    if e.kind in FREEZES:
        return freeze(e, releases, prior, fixed)
    if prior == "open":
        return "tracked"
    if prior == "closed":
        return "pre-fix" if fixed in ("fixed-not-released", "older-than-fix") else "needs-reopen"
    if e.release not in releases:
        return "new" if e.kind == "crash" and e.people >= SERIOUS else "review"
    if e.beta and e.people <= 1:
        return "review"
    if e.kind == "crash" and (e.people >= 2 or e.events >= 3 or e.release == releases[0]):
        return "new"
    if e.kind == "error" and (e.identities >= 2 or (e.events >= 3 and e.identities >= 1)):
        return "new"
    return "review"


def freeze(e, releases, prior, fixed):
    """Founder rule (#4908): our code, 3 identities and seen on the newest version.
    Everything else stays in the weekly list."""
    if prior == "open":
        return "tracked"
    if e.stack != "app":
        return "weekly"
    if prior == "closed":
        # Old versions keep reporting a repaired freeze, so count this version alone.
        if (fixed in ("fixed-not-released", "older-than-fix") or e.release not in releases
                or dict(e.seen).get(e.release, 0) < SERIOUS):
            return "weekly"
        return "needs-reopen"
    if e.people >= SERIOUS and releases[0] in dict(e.seen):
        return "new"
    return "weekly"


def priority(e):
    if e.kind == "crash" and e.people >= SERIOUS:
        return "P0-critical"
    if e.kind == "crash" and e.people >= 2:
        return "P1-high"
    return "P2-medium"


def row(key, e, decision):
    if not SHORT.fullmatch(key) or e.area not in {*OWNED.values(), *AREAS.values(), *ERROR_AREA.values(), "dev-infra"}:
        raise ValueError("Unknown evidence")
    threshold = ""
    if e.kind == "hang":
        threshold = " 5s" if version(e.release) >= (2, 6, 3) else " 2s"
    return (f"| {key} | {e.release} | {e.kind}{threshold} | {e.events} | {e.identities} | "
            f"{e.stack} | {e.area} | {decision} |")


def table(rows):
    return "\n".join(["| Group | Version | Signal | Reports | IDs counted | Stack | Area | Decision |",
                      "|---|---|---|---:|---:|---|---|---|", *rows])
