#!/bin/bash
# #3142: the single writer of the app's interface String Catalog
# (Sources/EnviousWispr/Resources/Localizable.xcstrings).
#
# The compiler extracts every localizable literal into per-file `.stringsdata`
# (SWIFT_EMIT_LOC_STRINGS). A normal CLI build does NOT rewrite the committed
# catalog (measured 2026-09-24), so this script is how the catalog follows the code:
#
#   l10n-catalog-sync.sh --update --derived-data <dir> --configuration Release
#       syncs the committed catalog from that build's production `.stringsdata`.
#   l10n-catalog-sync.sh --check  --derived-data <dir> --configuration Release
#       syncs a scratch copy and fails (exit 1) if it differs from the committed
#       catalog, printing the added, removed and changed keys. Exit 2: could not run.
#   l10n-catalog-sync.sh --list-inputs --derived-data <dir> --configuration Release|Dev
#       prints the `.stringsdata` files this script would read, relative to <dir>,
#       NUL-separated, and changes nothing (#3524: scripts/lib/l10n-build-receipt.py
#       fingerprints exactly this set, so the eligibility rules have one owner).
#
# Dev --check and --update require --expect-inputs and a matching build receipt.
# Dev updates are partial repairs: they never remove committed keys or translations.
# Release remains the authority for shipped text, removals and configuration differences:
# the catalog holds the text that SHIPS, and a Dev build also extracts copy from
# `#if DEBUG` screens, excluded when listed in DEV_ONLY_KEYS or proven debug-only.
#
# Inputs are an EXPLICIT production-target list, never a directory sweep: the same
# derived-data tree also holds third-party and test-target `.stringsdata`, and a test
# string in the shipped catalog would be a translation nobody needs. A production
# target with no `.stringsdata`, or a project target the lists do not know (any
# name: third-party packages build under their own `<Package>.build` directories),
# stops the run.
#
# `xcstringstool sync` resets manual entries to extracted/new (measured). The three
# Phase 1 semantic keys are manual on purpose (curated translator comments): each
# keeps its committed object, with its English taken from the code's single
# extracted default, so changing that default is ordinary drift, not a refusal.
#
# What's New (#3142 PR 2E) is not extracted: its English stays direct Swift literals that
# the GitHub release notes parse from source text. `scripts/ci/render-release-notes.py
# --catalog-seed-json` names every title, description and bullet (`whatsNew.<id>.title`,
# `.description`, `.bullet.<n>`) with its English, and this script writes those keys as
# manual entries whose English comes from that seed, the way extracted keys take theirs
# from the code. A seed key keeps its comment and translations; changed English flags the
# translations for review; a key gone from the seed is removed. A seed the renderer
# refuses, or one colliding with an extracted key, stops the run.
#
# Permission prompts and the Services menu (#3142 Phase 3) live in Info.plist, the English
# source. The same seeded-entry rules write InfoPlist.xcstrings (every NS...UsageDescription
# plus NSHumanReadableCopyright, keyed by the plist key) and ServicesMenu.xcstrings (each
# NSServices item's default title, keyed by that title, so a changed title starts untranslated).
# All three catalogs are computed and validated before --update writes any of them.
#
# Completeness (#3142 Phase 4): every language other than English present in the three
# catalogs must be complete. Each key has a value in it, every string unit is `translated`
# (not `new` or `needs_review`), and each carries the English placeholders (position and type;
# reordering is fine). --check fails on it (INCOMPLETE); --update reports it and never supplies
# a translation. With English only there is nothing to check. Key "" is exempt.
#
# Toolchain: catalog serialization can change between Xcode builds, so the script
# refuses to run under any build but the pinned one (CI pins the same build in
# .github/actions/xcode-ci-setup/action.yml).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

exec python3 - "$REPO_ROOT" "$@" <<'PY'
import argparse, copy, json, pathlib, plistlib, re, shutil, subprocess, sys, tempfile

REPO = pathlib.Path(sys.argv[1])
PINNED_XCODE_BUILD = "27B52"  # Xcode 27.2; keep equal to .github/actions/xcode-ci-setup/action.yml and .github/workflows/release.yml

# Production targets whose code ships in the app, in Project.swift order. A new
# first-party module must be added here (or to NON_PRODUCTION) or the run stops.
PRODUCTION_TARGETS = [
    "EnviousWisprCore", "EnviousWisprObservabilityCore", "EnviousWisprStorage",
    "EnviousWisprModelDelivery", "EnviousWisprLocalPolish", "EnviousWisprPostProcessing",
    "EnviousWisprAudio",
    "EnviousWisprServices", "EnviousWisprFluidAudioBridge", "EnviousWisprTranscribeCpp", "EnviousWisprASR",
    "EnviousWisprLLM", "EnviousWisprLlamaEngine", "EnviousWisprEG1Engine", "EnviousWisprWordCheck",
    "EnviousWisprPipeline",
    "EnviousWisprContacts", "EnviousWisprNoteApps",
    "EnviousWisprLivePreview", "EnviousWisprWhisperPreviewAdapter", "EnviousWisprAppKit",
    "EnviousWisprDesktopEffects", "EnviousWisprAppLive", "EnviousDecodeKit", "EnviousDecodeHelper",
    "EnviousWispr",
]
NON_PRODUCTION = {
    "EnviousWisprAppKitTestSupport", "EnviousWisprTests", "EnviousWisprASRTests",
    "EnviousWisprDesktopEffectsTests",
    "EnviousWisprCloudModelRoutineTests",
    "EnviousWisprCriticalTests",  # #4243: the cloud PR gut-check bundle
}
# The Share extension uses its own en/de resources. Its keys must not be
# reconciled into the containing app's String Catalog.
SEPARATE_LOCALIZATION_TARGETS = {"EnviousWisprShare"}

# Tuist-generated resource-bundle targets: recognized so they are not "unknown", never
# read (they hold resources, not compiled Swift).
GENERATED_RESOURCE_TARGETS = {
    "EnviousWispr_EnviousWisprAppKit", "EnviousWispr_EnviousWisprPostProcessing",
    # #4013: the bundled talker rules (`Sources/EnviousWisprServices/Resources`).
    "EnviousWispr_EnviousWisprServices",
}
# Binary-framework wrapper targets Xcode makes for a SwiftPM binaryTarget (#3735: CTranscribe;
# #4355: CWebRTCAEC, the meeting echo cleaner). They compile nothing; with the compilation cache
# on (CI) Xcode still writes a `.cas-config` into their `.build` folder. Accepted only while that
# folder holds no `.stringsdata` at all.
BINARY_PRODUCT_TARGETS = {"CTranscribe-product", "CWebRTCAEC-product"}
# Retired targets whose stale `.build` folder can survive in an old derived-data tree. Accepted
# only while every `.stringsdata` it holds is Xcode's ExtractedAppShortcutsMetadata (written even
# with extraction off); an empty folder or any real extraction still stops the run.
# EnviousWisprASRService: the XPC ASR helper, removed by #1908 (e7a9317c).
RETIRED_METADATA_ONLY_TARGETS = {"EnviousWisprASRService"}
# Phase 1 semantic keys: kept manual (curated translator comments). Their English
# lives in the code only; InterfaceCatalogSourceTests pins it.
MANUAL_KEYS = {
    "settings.aiPolish.enable.title",
    "menu.setupRequired.continue",
    "notification.update.ready.body",
}
# Keys a Dev build extracts and a Release build does not: copy inside `#if DEBUG` (#3524). Measured
# 2026-10-08 from Dev and Release builds of one commit (input tree feb9da81, Xcode 27A266a): 35
# keys only in Dev, 0 only in Release, 0 with different English; each literal sits inside
# `#if DEBUG` in DiagnosticsSettingsView.swift or ProviderSetup.swift. Provenance:
# docs/audits/2026-10-07-ci-failure-audit/pr3-c2-dev-vs-release.txt and pr3-c2-dev-only-provenance.txt
# (main checkout). A Dev check ignores these keys only while they are absent from the committed
# catalog; the Release check fails if one of them is ever extracted for Release.
# #3894 adds the 8 Pill Preview keys from PillPreviewSection.swift (`#if DEBUG` since #3736).
DEV_ONLY_KEYS = frozenset({
    '%@: %@',
    '%lldms',
    'All log events are also sent to the macOS unified logging system. View them in Console.app by filtering for subsystem: com.enviouswispr.app',
    'Audio duration:',
    'Batch ASR:',
    'Clear Logs',
    'Copy Diagnostics',
    'Copy Log Path',
    'Debug Mode',
    'Debug builds only. ON routes Apple Intelligence polish through the local .fmadapter at EW_AFM_ADAPTER_PATH; OFF uses the stock model. Flips live on the next dictation. %@',
    'Diagnostics',
    'Enable debug mode',
    'Forces the onboarding Apple Intelligence note. Pair with "Restart Onboarding…" to see each state. Debug builds only.',
    'HW: %@',
    'Log Files',
    'Log Level',
    'Logs are stored at ~/Library/Logs/EnviousWispr/. Maximum 10 MB per file, 5 files retained.',
    'Model status:',
    'Not previewable',
    'OS: %@',
    'OSLog',
    'Open Console.app',
    'Open Log Directory',
    'Performance',
    'Persists across relaunches. Toggle with Cmd+Shift+D from anywhere.',
    'Pill',
    'Pill Preview',
    'Pill review mode',
    'Pipeline Benchmark Results',
    'Play any pill on demand to see how it looks and how long it stays. Uses the real pill code. Buttons on a preview do nothing. Debug builds only.',
    'Play does nothing while a real dictation or a real pill is on screen, so a preview never replaces a real one.',
    'Re-runs the onboarding flow without wiping app state. Disabled during recording.',
    'Restart Onboarding…',
    'Run ASR Benchmark',
    'Run Pipeline Benchmark',
    'Save dictation audio for debugging',
    "Saves a local copy of each dictation's audio for diagnosing transcription issues. Stored only on this Mac, newest 500 recordings kept. Persists across rebuilds. Applies starting with your very next dictation.",
    'Streaming finalize:',
    'Streaming vs Batch WER:',
    'Total: %lldms',
    'Use tuned on-device adapter (PoC)',
})
RECEIPT_HELPER = REPO / "scripts/lib/l10n-build-receipt.py"
CATALOG = REPO / "Sources/EnviousWispr/Resources/Localizable.xcstrings"
WHATS_NEW_SOURCE = REPO / "Sources/EnviousWisprAppKit/Views/Settings/WhatsNewContent.swift"
RENDERER = REPO / "scripts/ci/render-release-notes.py"
WHATS_NEW_PREFIX = "whatsNew."
# Permission prompts and the Services menu (#3142 Phase 3): Info.plist is their English
# source; these two catalogs are written from it and compiled to InfoPlist.strings and
# ServicesMenu.strings, which macOS reads in the user's language.
INFO_PLIST = REPO / "Sources/EnviousWispr/Resources/Info.plist"
INFOPLIST_CATALOG = REPO / "Sources/EnviousWispr/Resources/InfoPlist.xcstrings"
SERVICESMENU_CATALOG = REPO / "Sources/EnviousWispr/Resources/ServicesMenu.xcstrings"


class Refused(Exception):
    pass


def xcode_build():
    out = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True)
    if out.returncode != 0:
        raise Refused(f"xcodebuild -version failed: {out.stderr.strip()}")
    for line in out.stdout.splitlines():
        if line.startswith("Build version "):
            return line.split()[-1]
    raise Refused(f"no build version in xcodebuild -version output: {out.stdout!r}")


def collect_inputs(derived, configuration):
    base = derived / "Build/Intermediates.noindex/EnviousWispr.build" / configuration
    if not base.is_dir():
        raise Refused(f"no build intermediates at {base}")
    present = {p.name[: -len(".build")] for p in base.glob("*.build") if p.is_dir()}
    unknown = sorted(present - set(PRODUCTION_TARGETS) - NON_PRODUCTION
                     - SEPARATE_LOCALIZATION_TARGETS - GENERATED_RESOURCE_TARGETS)
    for name in [u for u in unknown if u in RETIRED_METADATA_ONLY_TARGETS]:
        found = sorted((base / f"{name}.build").rglob("*.stringsdata"))
        if found and all(p.name == "ExtractedAppShortcutsMetadata.stringsdata" for p in found):
            unknown.remove(name)
    for name in [u for u in unknown if u in BINARY_PRODUCT_TARGETS]:
        if not any((base / f"{name}.build").rglob("*.stringsdata")):
            unknown.remove(name)
    if unknown:
        raise Refused(f"project targets the target lists do not know: {unknown}")
    files, missing = [], []
    for target in PRODUCTION_TARGETS:
        # Xcode writes ExtractedAppShortcutsMetadata.stringsdata into every target even with
        # extraction OFF, so it cannot count as compiler output.
        found = sorted(
            p for p in (base / f"{target}.build").glob("Objects-normal/*/*.stringsdata")
            if p.name != "ExtractedAppShortcutsMetadata.stringsdata"
        )
        if not found:
            missing.append(target)
        files.extend(found)
    if missing:
        raise Refused(f"production targets with no .stringsdata (extraction off or not built): {missing}")
    return files


def verified_dev_snapshot(derived, receipt, expected, work):
    """Copy the eligible Dev extraction into work, verify the COPY against the receipt, and return
    the copied files. The catalogs are then judged from bytes the receipt certifies, so a build
    rewriting the originals meanwhile cannot produce a defect; a change during the copy fails
    verification (could not run)."""
    mirror = work / "dev-extraction"
    for f in collect_inputs(derived, "Dev"):
        dest = mirror / f.relative_to(derived)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(f, dest)
    proof = subprocess.run([sys.executable, str(RECEIPT_HELPER), "verify", "--receipt", str(receipt),
                            "--expect-inputs", expected, "--derived-data", str(mirror), "--configuration", "Dev"],
                           capture_output=True, text=True)
    if proof.returncode != 0:
        raise Refused(f"could not run: could not verify the Dev build receipt against the pushed code. "
                      f"{(proof.stderr or proof.stdout).strip()}")
    print(proof.stdout.strip())
    return collect_inputs(mirror, "Dev")


# --- New debug-only text in Dev checks and updates (#3524 PR 3; #3930) ---
# A NEW key the Dev build extracts and the committed catalog lacks is a defect, unless the compiler's
# own record proves every occurrence sits inside `#if DEBUG`: then both Dev modes exclude it
# automatically and report a warning. The Release check in CI stays the authority.
# The proof is conservative: an unresolved source path, an ambiguous one, a directive the scanner
# cannot read, malformed nesting, a line the scanner cannot classify, or any condition other than
# exactly `DEBUG` gives no exemption, so the key stays a defect.
class Unsupported(Exception):
    pass


def directive_frames(text):
    """{line number: [(kind, condition), ...]} of the `#if` frames active on each line, where kind is
    "if"/"elseif"/"else". Directives inside block comments and multi-line strings are ignored.
    Raises Unsupported on raw strings, interpolation containing quotes, or malformed nesting."""
    frames, out = [], {}
    block, multi = 0, False
    for number, line in enumerate(text.split("\n"), 1):
        out[number] = list(frames)
        stripped = line.lstrip()
        if not block and not multi and stripped.startswith("#") and not stripped.startswith('#"'):
            if "/*" in stripped or "*/" in stripped:
                raise Unsupported("block comment on a directive line")
            word, _, rest = stripped.partition(" ")
            rest = rest.split("//")[0].strip()
            if word.startswith("#sourceLocation"):
                raise Unsupported("source location remapping")
            if word == "#if":
                frames.append(("if", rest))
            elif word == "#elseif":
                if not frames:
                    raise Unsupported("#elseif without #if")
                frames[-1] = ("elseif", rest)
            elif word == "#else":
                if not frames:
                    raise Unsupported("#else without #if")
                frames[-1] = ("else", frames[-1][1])
            elif word == "#endif":
                if not frames:
                    raise Unsupported("#endif without #if")
                frames.pop()
            elif word in ("#warning", "#error", "#available", "#unavailable", "#selector",
                          "#keyPath", "#file", "#fileID", "#filePath", "#line", "#column", "#function",
                          "#dsohandle", "#Preview", "#expect", "#require"):
                pass
            elif word.startswith("#if") or word.startswith("#else"):
                raise Unsupported(f"directive {word!r}")
            continue
        i = 0
        while i < len(line):
            if block:
                if line.startswith("*/", i):
                    block -= 1
                    i += 2
                elif line.startswith("/*", i):
                    block += 1
                    i += 2
                else:
                    i += 1
                continue
            if multi:
                if line[i] == "\\":
                    raise Unsupported("escape in multi-line string")
                if line.startswith('"""', i):
                    multi = False
                    i += 3
                else:
                    i += 1
                continue
            if line.startswith("//", i):
                break
            if line.startswith("/*", i):
                block += 1
                i += 2
            elif line.startswith('#"', i) or line.startswith('#"""', i):
                raise Unsupported("raw string literal")
            elif line.startswith('"""', i):
                multi = True
                i += 3
            elif line[i] == '"':
                j = i + 1
                while j < len(line) and line[j] != '"':
                    if line.startswith("\\(", j):
                        depth, k = 1, j + 2
                        while k < len(line) and depth:
                            if line[k] == '"':
                                raise Unsupported("interpolation containing a string")
                            depth += {"(": 1, ")": -1}.get(line[k], 0)
                            k += 1
                        j = k
                    elif line[j] == "\\":
                        j += 2
                    else:
                        j += 1
                if j >= len(line):
                    raise Unsupported("unterminated string literal")
                i = j + 1
            else:
                i += 1
    if frames or block or multi:
        raise Unsupported("unclosed #if, comment or string at end of file")
    return out


def resolve_source(source, source_root):
    """The one file under source_root/Sources/ that an absolute build-time path names, or None."""
    marker = "/Sources/"
    found, start = [], source.find(marker)
    while start != -1:
        rel = "Sources/" + source[start + len(marker):]
        candidate = source_root / rel
        if ".." not in pathlib.Path(rel).parts and candidate.is_file() and not candidate.is_symlink():
            try:
                candidate.resolve().relative_to((source_root / "Sources").resolve())
            except ValueError:
                pass
            else:
                found.append(rel)
        start = source.find(marker, start + 1)
    return found[0] if len(found) == 1 else None


def source_root_is_receipt_code(source_root, expected):
    """True when the working bytes under source_root have the input digest the receipt names, so
    the `#if DEBUG` proof reads the code that was built; otherwise prints why and grants nothing."""
    digest = subprocess.run([sys.executable, str(RECEIPT_HELPER), "input-digest", "--repo", str(source_root),
                             "--configuration", "Dev"], capture_output=True, text=True)
    try:
        actual = json.loads(digest.stdout)["input_digest"] if digest.returncode == 0 else None
    except (ValueError, KeyError, TypeError):
        actual = None
    if actual != expected:
        why = (digest.stderr or digest.stdout).strip()[:300] if actual is None else f"its input digest is {actual[:12]}"
        print(f"NOTE: no #if DEBUG exemption: {source_root} is not the code the Dev build receipt names ({why}).")
        return False
    return True


def debug_only_proof(key, files, source_root):
    """[(rel path, line)] when every extraction record of key sits inside an `#if DEBUG` (or
    `#elseif DEBUG`) branch of a resolvable source file; None otherwise."""
    records = []
    for f in files:
        data = json.loads(f.read_text())
        for entry in data.get("tables", {}).get("Localizable", []):
            if entry.get("key") == key:
                records.append((data.get("source"), (entry.get("location") or {}).get("startingLine")))
    if not records:
        return None
    proof, scanned = [], {}
    for source, line in records:
        if not isinstance(source, str) or not isinstance(line, int):
            return None
        rel = resolve_source(source, source_root)
        if rel is None:
            return None
        if rel not in scanned:
            try:
                scanned[rel] = directive_frames((source_root / rel).read_text())
            except (Unsupported, OSError, UnicodeDecodeError):
                scanned[rel] = None
        frames = scanned[rel]
        if frames is None or line not in frames:
            return None
        active = frames[line]
        if not any(kind in ("if", "elseif") and cond.strip().strip("()").strip() == "DEBUG" for kind, cond in active):
            return None
        proof.append((rel, line))
    return proof


def extracted_defaults(files):
    """key -> set of extracted English values (None when the key is the English)."""
    seen = {}
    for f in files:
        data = json.loads(f.read_text())
        for entry in data.get("tables", {}).get("Localizable", []):
            seen.setdefault(entry["key"], set()).add(entry.get("value"))
    return seen


def english(entry):
    unit = entry.get("localizations", {}).get("en", {}).get("stringUnit", {})
    return unit.get("value")


def whats_new_seed(source):
    """key -> English for every What's New field, from the release-notes parser. Refuses
    rather than returning a partial seed: a missing key would be deleted from the catalog."""
    run = subprocess.run(
        [sys.executable, str(RENDERER), "--swift-file", str(source), "--catalog-seed-json"],
        capture_output=True, text=True)
    if run.returncode != 0:
        raise Refused(f"What's New seed refused by the renderer: {run.stderr.strip() or run.stdout.strip()}")
    try:
        seed = json.loads(run.stdout)
    except ValueError as error:
        raise Refused(f"What's New seed is not JSON: {error}")
    if not isinstance(seed, dict) or not seed:
        raise Refused("What's New seed is empty or not a key-to-English object")
    for key, value in seed.items():
        if not key.startswith(WHATS_NEW_PREFIX) or not isinstance(value, str) or not value.strip():
            raise Refused(f"What's New seed entry {key!r} is not a {WHATS_NEW_PREFIX}* key with English")
    return seed


def whats_new_comment(key):
    """The translator note a new What's New entry starts with; an existing entry keeps its own."""
    entry_id, field = key[len(WHATS_NEW_PREFIX):].split(".", 1)
    if field == "title":
        what = "the title of one feature announcement"
    elif field == "description":
        what = "the paragraph under one feature announcement's title"
    else:
        what = f"point {int(field.split('.')[1]) + 1} of the list under one feature announcement"
    return f"Settings > What's New: {what} (entry {entry_id})."


def info_plist_seeds(path):
    """(InfoPlist seed, ServicesMenu seed) from the app's Info.plist: every top-level key with
    the NS prefix and UsageDescription suffix plus NSHumanReadableCopyright, keyed by the plist
    key; every NSServices item's NSMenuItem default title, keyed by that title. Refuses a
    value that is not a nonempty string, an unexpected NSServices shape, or two Services items
    with one title (their catalog entries would collapse into one)."""
    with open(path, "rb") as fh:
        plist = plistlib.load(fh)
    if not isinstance(plist, dict):
        raise Refused(f"{path.name} is not a dictionary")
    info = {}
    for key in sorted(plist):
        if (key.startswith("NS") and key.endswith("UsageDescription")) or key == "NSHumanReadableCopyright":
            value = plist[key]
            if not isinstance(value, str) or not value.strip():
                raise Refused(f"{path.name} {key} is not a nonempty string")
            info[key] = value
    if not any(key.endswith("UsageDescription") for key in info):
        raise Refused(f"{path.name} has no permission prompts; is this the app's Info.plist?")
    services = {}
    items = plist.get("NSServices", [])
    if not isinstance(items, list):
        raise Refused(f"{path.name} NSServices is not an array")
    for item in items:
        menu = item.get("NSMenuItem") if isinstance(item, dict) else None
        title = menu.get("default") if isinstance(menu, dict) else None
        if not isinstance(title, str) or not title.strip():
            raise Refused(f"{path.name} has a Services item without an NSMenuItem default title")
        if title in services:
            raise Refused(f"{path.name} has two Services items titled {title!r}")
        services[title] = title
    return info, services


def info_plist_comment(key):
    if key == "NSHumanReadableCopyright":
        return "About box: the copyright line. Legal text: keep the company name and the years exactly."
    return (f"macOS permission prompt ({key}), shown when the app first asks for this access. "
            "Say exactly what the app does with it, no more and no less.")


def services_menu_comment(_key):
    return ("macOS Services menu item, shown in other apps' Services menu: adds the selected text "
            "to EnviousWispr's words.")


def seeded_entry(before, value, default_comment, source_language):
    """A catalog entry whose English comes from a source seed rather than the compiler: the
    existing comment and non-English localizations are kept, English is the seed's, manual,
    in state `translated` so it is compiled into the English table. Shared by What's New and
    the Info.plist tables."""
    others = {lang: copy.deepcopy(unit) for lang, unit in before.get("localizations", {}).items()
              if lang != source_language}
    return {
        "comment": before.get("comment") or default_comment,
        "extractionState": "manual",
        "localizations": {source_language: {"stringUnit": {"state": "translated", "value": value}}} | others,
    }


def flag_changed_translations(committed_strings, synced_strings, source_language):
    """A translation of English that has since changed must not ship as current.
    xcstringstool flags this itself only for entries whose English it owns (measured: not for
    manual or `translated` English), so the rule lives here."""
    for key, entry in synced_strings.items():
        before = english_units(committed_strings.get(key, {}), source_language)
        if not before or before == english_units(entry, source_language):
            continue
        for lang, unit in entry.get("localizations", {}).items():
            if lang != source_language:
                flag_for_review(unit)


def sync_seeded_table(catalog_path, seed, default_comment):
    """A catalog written entirely from a source seed: exactly the seed's keys, each through
    `seeded_entry`; a key the source no longer has is removed, unless it has a translation
    (`keep_translated_removals`)."""
    committed = json.loads(catalog_path.read_text())
    source_language = committed.get("sourceLanguage", "en")
    synced = copy.deepcopy(committed)
    synced["strings"] = {key: seeded_entry(committed["strings"].get(key, {}), value, default_comment(key),
                                           source_language)
                         for key, value in seed.items()}
    flag_changed_translations(committed["strings"], synced["strings"], source_language)
    synced["strings"] |= keep_translated_removals(committed["strings"], seed, source_language)
    return committed, synced


def keep_translated_removals(committed_strings, kept, source_language):
    """{key: entry} for keys gone from the source that still carry a translation (#3142 phase 5,
    architecture review item 1): each stays, marked `stale`, so an English copy edit never
    silently drops reviewed translations. They can be reused for the new key; only a person
    removes the stale entry, and that edit is the review's disposition."""
    stale = {}
    for key, entry in committed_strings.items():
        if key in kept or not any(lang != source_language for lang in entry.get("localizations", {})):
            continue
        stale[key] = copy.deepcopy(entry) | {"extractionState": "stale"}
    return stale


def keep_every_committed_key(committed_strings, synced_strings):
    """Dev --update never removes (#3524): a Dev build cannot show that a key is gone from the
    Release app (a `#if !DEBUG` literal is absent from it), so every committed key the sync would
    drop, or would newly mark `stale`, gets its complete committed entry back, translations and
    all. Returns the keys kept that way. Removal stays a Release-mode operation."""
    kept = []
    for key, entry in committed_strings.items():
        now = synced_strings.get(key)
        if now is None or (now.get("extractionState") == "stale" and entry.get("extractionState") != "stale"):
            synced_strings[key] = copy.deepcopy(entry)
            kept.append(key)
    return sorted(kept)


def xcstringstool_sync(start, files, work):
    """Run `xcstringstool sync` over a copy of `start` (a catalog object) and return the result."""
    work.mkdir()
    scratch = work / "Localizable.xcstrings"  # sync matches the table by FILE NAME
    scratch.write_text(json.dumps(start))
    args = ["xcrun", "xcstringstool", "sync", str(scratch)]
    for f in files:
        args += ["--stringsdata", str(f)]
    run = subprocess.run(args, capture_output=True, text=True)
    if run.returncode != 0:
        raise Refused(f"xcstringstool sync failed: {run.stderr.strip() or run.stdout.strip()}")
    return json.loads(scratch.read_text())


def string_units(node, path=()):
    """(path, stringUnit) for every stringUnit under `node`, one language's localization;
    `path` is the chain of keys from that root (variations, plural forms, substitutions).
    The one traversal the review flag and the completeness check both use."""
    if isinstance(node, dict):
        unit = node.get("stringUnit")
        if isinstance(unit, dict):
            yield path, unit
        for key, value in node.items():
            if key != "stringUnit":
                yield from string_units(value, path + (key,))
    elif isinstance(node, list):
        for index, value in enumerate(node):
            yield from string_units(value, path + (str(index),))


def flag_for_review(node):
    """Mark every translated stringUnit under `node` (plural/device variations and
    substitutions included) as needs_review."""
    for _, unit in string_units(node):
        if unit.get("state") == "translated":
            unit["state"] = "needs_review"


def english_units(entry, source_language):
    """path -> English value for every English stringUnit of `entry`, so a reworded plural
    form counts as changed English even when the top-level value is the same."""
    return {path: unit.get("value")
            for path, unit in string_units(entry.get("localizations", {}).get(source_language, {}))}


# --- Completeness (#3142 Phase 4) ---
# Every language other than English that the catalogs contain must be complete: each key
# has a value in that language, every one of its string units is `translated`, and each
# unit carries the same placeholders as the English it translates. With no such language
# (English only) there is nothing to check.
FORMAT_SPEC = re.compile(
    r"%(?:(\d+)\$)?(?:[-+0#' ]*(?=[\d*.])|[-+0#']*)(?:\d+|\*(?:\d+\$)?)?(?:\.(?:\d+|\*(?:\d+\$)?))?(hh|h|ll|l|q|L|z|t|j)?([@dDiuUxXoOfFeEgGcCsSpaA])")
SUBSTITUTION = re.compile(r"%#@([A-Za-z0-9_]+)@")
# The space flag counts only before a width or precision (`% 5d`): a bare `% d` reads the same
# as German prose ("83 % der"). A spec-like run ending in a letter the parser cannot read
# (`%10$k`) is compared as written. A % that starts neither is a percentage in prose ("83% of",
# "83 % der", "50%-60%"): text, not a placeholder.
UNREADABLE = re.compile(r"%[-+0-9#'$*.]*[A-Za-z@]")
# A single % right after a number, with at most one space between, is a percentage (German
# "83%ige") unless what follows can only be a placeholder: %@, a position (%1$) or a length
# (%lld), as in "1 %@ left". An escaped %% is read first.
INTEGER = re.compile(r"(?:hh|h|ll|l|q|z|t|j)?[dDiuU]")
AFTER_A_NUMBER = re.compile(r"[0-9][ \u00a0\u202f]?$")


def placeholders(text, prose_after_numbers=True):
    """Sorted placeholders of a format string: ("arg", position, type) with implicit positions
    counted in order, ("sub", name) for %#@name@, ("pct",) for %%, and ("lit", text) for a %
    this parser cannot read, which must then match exactly (fails closed); ("prose",) for a
    percentage in prose. `arguments` drops the last two kinds for comparison. Without
    `prose_after_numbers` a % after a number is read like any other (for a line that is
    formatted, whose every literal percent is %%)."""
    tokens, implicit, i = [], 0, 0
    while True:
        j = text.find("%", i)
        if j < 0:
            break
        if text.startswith("%%", j):
            tokens.append(("pct",))
            i = j + 2
            continue
        spec = FORMAT_SPEC.match(text, j)
        unambiguous = spec and (spec.group(1) or spec.group(2) or spec.group(3) == "@")
        if prose_after_numbers and AFTER_A_NUMBER.search(text, 0, j) and not unambiguous:
            tokens.append(("prose",))  # "83%ige", "83 % der": a percentage
            i = j + 1
            continue
        sub = SUBSTITUTION.match(text, j)
        if sub:
            tokens.append(("sub", sub.group(1)))
            i = sub.end()
            continue
        spec = FORMAT_SPEC.match(text, j)
        if spec:
            if "*" in spec.group(0):
                # A dynamic width or precision (`*` or `*2$`) consumes an argument of its own,
                # which this parser does not model; kept as written, at its position, so it must
                # match exactly and cannot move past another argument.
                tokens.append(("unsupported", implicit + 1, spec.group(0)))
                implicit += spec.group(0).count("*") + (0 if spec.group(1) else 1)
                i = spec.end()
                continue
            if spec.group(1):
                position = int(spec.group(1))
            else:
                implicit += 1
                position = implicit
            tokens.append(("arg", position, (spec.group(2) or "") + spec.group(3)))
            i = spec.end()
            continue
        lit = UNREADABLE.match(text, j)
        if lit:
            tokens.append(("lit", lit.group(0)))
            i = lit.end()
        else:
            tokens.append(("prose",))
            i = j + 1
    return sorted(tokens, key=repr)


def shown_on_mac(path):
    """Whether a unit at `path` is text the Mac app can display: not a substitution's form, and
    not another device's (`variations/device/iphone`); plain, plural, and device `mac` or
    `other` all are."""
    if path[:1] == ("substitutions",):
        return False
    if "device" in path:
        index = path.index("device") + 1
        return index < len(path) and path[index] in ("mac", "other")
    return True


def spells_out_a_count(german, english):
    """True when `german` is `english` less its one integer argument: a plural form other than
    `other` may write its number as a word ("ein Wort" for "%lld words"). With two integers
    ("Page %lld of %lld") the counted one is unknown, so nothing may go; nor may anything else."""
    integers = [t for t in english if t[0] == "arg" and INTEGER.fullmatch(t[2])]
    return len(integers) == 1 and sorted(german + integers, key=repr) == english


def arguments(tokens):
    """The tokens that consume or name a format argument (not %% or a prose %)."""
    return [t for t in tokens if t[0] not in ("pct", "prose")]


def incompleteness(strings, source_language, languages):
    """{language: [(key, reason)]} for `strings`, checking every language in `languages`: the
    non-English languages present in ANY of the three catalogs, so German in one catalog
    requires it in all three."""
    languages = sorted(languages)
    report = {}
    for lang in languages:
        problems = []
        for key, entry in strings.items():
            if key == "":  # Text("") extracts an empty key with nothing to translate
                continue
            if entry.get("extractionState") == "stale":  # never shown; kept for review
                continue
            english = english_units(entry, source_language) or {(): key}  # key-only: the key is the English
            translated = dict(string_units(entry.get("localizations", {}).get(lang, {})))
            if not any(shown_on_mac(path) for path in translated):
                # Substitution forms alone, or another device's text alone, leave the Mac app
                # nothing to display in this language.
                problems.append((key, "missing"))
                continue
            # English here is always one plain value (fresh extraction, seeded entries and manual
            # keys all write it that way), so German forms are checked against it; a German plural
            # must still include `other`, the form every language requires. The same plain English
            # means a German substitution (%#@name@, with its own argument number) never matches it.
            for path in translated:
                if "plural" in path:
                    group = path[:path.index("plural") + 1]
                    if group + ("other",) not in translated:
                        problems.append((key, f"missing {'/'.join(group + ('other',))}"))
            for path, unit in translated.items():
                where = "/".join(path) or "value"
                if unit.get("state") != "translated":
                    problems.append((key, f"{where} is {unit.get('state')}"))
                reference = english.get(path, english.get(()))
                if reference is None:
                    reference = next(iter(english.values()))
                value = unit.get("value")
                if not isinstance(value, str) or not value.strip():
                    problems.append((key, f"{where} has no value"))
                    continue
                # English comes from the compiler, so it is read strictly ("Step 1 %d of 3"); a
                # line with arguments is formatted whole, so its German is read strictly too, and
                # only a line without them reads "83%ige" as a percentage.
                source = placeholders(reference or "", prose_after_numbers=False)
                german = placeholders(value, prose_after_numbers=not arguments(source))
                if arguments(german) != arguments(source) and not (
                        "plural" in path and path[-1] != "other"
                        and spells_out_a_count(arguments(german), arguments(source))):
                    problems.append((key, f"{where} placeholders differ from English"))
                elif arguments(source) and ("prose",) in german:
                    # With arguments the whole line is formatted, so a lone % would be read as
                    # one ("100 % auf" is `% a`); a literal percent there must be written %%.
                    problems.append((key, f"{where} has a % that must be written %%"))
        if problems:
            report[lang] = problems
    return report


def sync(committed_path, files, work, seed):
    committed = json.loads(committed_path.read_text())
    synced = xcstringstool_sync(committed, files, work / "incremental")
    # An incremental sync KEEPS an English value already in the catalog when the
    # code carries none (key-only literals) or when the entry is marked translated
    # (measured 2026-09-24), so a hand-edited English value would pass as in sync.
    # English for every extracted key therefore comes from a sync of an EMPTY
    # catalog: the code alone decides it. The incremental result only contributes
    # what a later phase adds beside English (translations).
    fresh = xcstringstool_sync({k: v for k, v in committed.items() if k != "strings"} | {"strings": {}},
                               files, work / "fresh")
    for key, entry in fresh["strings"].items():
        if key in MANUAL_KEYS:
            continue
        others = {lang: unit for lang, unit in synced["strings"].get(key, {}).get("localizations", {}).items()
                  if lang != committed.get("sourceLanguage", "en")}
        merged = dict(entry)
        if others:
            merged["localizations"] = dict(entry.get("localizations", {})) | others
        synced["strings"][key] = merged
    extracted = extracted_defaults(files)
    for key in sorted(MANUAL_KEYS):
        if key not in extracted:
            raise Refused(f"manual key {key!r} is not extracted from any production source")
        defaults = extracted[key]
        if len(defaults) != 1 or None in defaults:
            raise Refused(f"manual key {key!r} needs exactly one English default in code, found {sorted(map(str, defaults))}")
        if key not in committed["strings"] or english(committed["strings"][key]) is None:
            raise Refused(f"manual key {key!r} has no English entry in the committed catalog")
        if set(committed["strings"][key]["localizations"]["en"]) != {"stringUnit"}:
            # Plural/device variations or substitutions would describe English the
            # code no longer extracts; nothing here could reconcile them.
            raise Refused(f"manual key {key!r}: English must be a plain stringUnit (no variations or substitutions)")
        # Keep the curated object (comment, manual state); English comes from the code.
        entry = copy.deepcopy(committed["strings"][key])
        entry["localizations"]["en"]["stringUnit"]["value"] = next(iter(defaults))
        synced["strings"][key] = entry
    # What's New: never extracted, so the seed alone decides its keys and English.
    colliding = sorted(k for k in fresh["strings"] if k.startswith(WHATS_NEW_PREFIX))
    if colliding:
        raise Refused(f"extracted keys use the What's New prefix {WHATS_NEW_PREFIX!r}: {colliding}")
    source_language = committed.get("sourceLanguage", "en")
    for key, value in seed.items():
        # The screen looks these keys up at run time, hence `translated` English.
        synced["strings"][key] = seeded_entry(committed["strings"].get(key, {}), value,
                                              whats_new_comment(key), source_language)
    flag_changed_translations(committed["strings"], synced["strings"], source_language)
    # The code decides which keys exist: exactly the fresh extraction (which
    # includes the verified manual keys) plus the What's New seed. A key gone from
    # either is removed, unless it still carries a translation: that stays `stale`.
    kept = [*fresh["strings"], *seed]
    synced["strings"] = {k: synced["strings"][k] for k in kept}
    synced["strings"] |= keep_translated_removals(committed["strings"], set(kept), source_language)
    return committed, synced


def diff(committed, synced):
    a, b = committed["strings"], synced["strings"]
    added = sorted(set(b) - set(a))
    removed = sorted(set(a) - set(b))
    changed = sorted(k for k in set(a) & set(b) if a[k] != b[k])
    return added, removed, changed


def write_catalog(path, obj):
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2, separators=(",", " : ")) + "\n")


def main(argv):
    parser = argparse.ArgumentParser(prog="l10n-catalog-sync.sh")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--update", action="store_true")
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--list-inputs", action="store_true")
    parser.add_argument("--derived-data", required=True, type=pathlib.Path)
    parser.add_argument("--configuration", required=True, choices=["Release", "Dev"])
    parser.add_argument("--expect-inputs", help="Dev --check/--update: the pushed code's input digest "
                        "(l10n-build-receipt.py input-digest --commit <sha>)")
    parser.add_argument("--receipt", type=pathlib.Path, help="Dev --check/--update: default <derived-data>/ew-l10n-receipt.json")
    parser.add_argument("--source-root", type=pathlib.Path, default=REPO,
                        help="Dev --check/--update: the checkout whose Sources/ the extraction's source paths are read "
                             "from (default: this script's checkout, the pushed snapshot in the hook)")
    parser.add_argument("--dev-derived-data", type=pathlib.Path,
                        help="Release --check only: a Dev build of the same code (its receipt must match "
                             "--expect-inputs); enables the warning for DEV_ONLY_KEYS found in neither build")
    parser.add_argument("--catalog", type=pathlib.Path, default=CATALOG)
    parser.add_argument("--whats-new-source", type=pathlib.Path, default=WHATS_NEW_SOURCE)
    parser.add_argument("--info-plist", type=pathlib.Path, default=INFO_PLIST)
    parser.add_argument("--infoplist-catalog", type=pathlib.Path, default=INFOPLIST_CATALOG)
    parser.add_argument("--servicesmenu-catalog", type=pathlib.Path, default=SERVICESMENU_CATALOG)
    args = parser.parse_args(argv)
    snapshot = None
    try:
        if args.list_inputs:
            files = collect_inputs(args.derived_data, args.configuration)
            sys.stdout.write("".join(f"{p.relative_to(args.derived_data)}\0" for p in files))
            return 0
        dev = args.configuration == "Dev"
        if dev and not args.expect_inputs:
            raise Refused("--configuration Dev needs --expect-inputs <the input digest of the code the Dev build is of>")
        if args.dev_derived_data and (dev or not args.check or not args.expect_inputs):
            raise Refused("--dev-derived-data goes with --check --configuration Release and --expect-inputs")
        build = xcode_build()
        if build != PINNED_XCODE_BUILD:
            raise Refused(f"Xcode build {build} is not the pinned {PINNED_XCODE_BUILD}")
        dev_keys = None
        if dev or args.dev_derived_data:
            snapshot = tempfile.TemporaryDirectory(prefix="l10n-dev-snapshot-")
        if dev:
            # The Dev extraction may be judged only when its receipt says it is of the pushed code,
            # and only from the copy that was verified.
            receipt = args.receipt or args.derived_data / "ew-l10n-receipt.json"
            files = verified_dev_snapshot(args.derived_data, receipt, args.expect_inputs, pathlib.Path(snapshot.name))
            dev_keys = set(extracted_defaults(files))
        else:
            files = collect_inputs(args.derived_data, args.configuration)
            if args.dev_derived_data:
                receipt = args.receipt or args.dev_derived_data / "ew-l10n-receipt.json"
                dev_keys = set(extracted_defaults(verified_dev_snapshot(
                    args.dev_derived_data, receipt, args.expect_inputs, pathlib.Path(snapshot.name))))
        extracted_keys = set(extracted_defaults(files))
        seed = whats_new_seed(args.whats_new_source)
        info_seed, services_seed = info_plist_seeds(args.info_plist)
        # Every catalog is computed and validated before any is written, so a seed, parse or
        # validation refusal leaves all three untouched.
        with tempfile.TemporaryDirectory() as tmp:
            committed, synced = sync(args.catalog, files, pathlib.Path(tmp), seed)
        dev_only_leak = sorted(DEV_ONLY_KEYS & extracted_keys) if not dev else []
        if not dev and dev_keys is not None:
            neither = sorted(DEV_ONLY_KEYS - dev_keys - extracted_keys)
            if neither:
                print(f"WARNING: {len(neither)} DEV_ONLY_KEYS member(s) found in neither this Release extraction "
                      "nor the given Dev build of the same code; the list may be stale:")
                for k in neither:
                    print(f"  {k!r}")
        if dev:
            # Debug-only copy a Dev build adds: ignored only while the committed catalog lacks it.
            # Changed English, removed keys and German gaps on every other key are judged as usual.
            ignored = sorted(k for k in DEV_ONLY_KEYS if k in synced["strings"] and k not in committed["strings"])
            for k in ignored:
                del synced["strings"][k]
            print(f"Dev-only keys ignored: {len(ignored)} of {len(DEV_ONLY_KEYS)} listed")
            new_keys = sorted(k for k in synced["strings"] if k not in committed["strings"] and k not in DEV_ONLY_KEYS)
            proofs = {k: proof for k in new_keys if (proof := debug_only_proof(k, files, args.source_root))}
            # The source digest is read AFTER every proof read, so an edit made before or during the
            # reads moves the digest and grants nothing.
            if proofs and not source_root_is_receipt_code(args.source_root, args.expect_inputs):
                proofs = {}
            for k, proof in proofs.items():
                del synced["strings"][k]
                where = ", ".join(f"{rel}:{line}" for rel, line in proof)
                print(f"WARNING: new text inside #if DEBUG, judged as Dev-only: {k!r} ({where}). "
                      "Automatically excluded from Dev checks and updates; CI's Release check stays the authority.")
            unseen = sorted(DEV_ONLY_KEYS - extracted_keys)
            if unseen:
                print(f"WARNING: {len(unseen)} DEV_ONLY_KEYS member(s) not extracted by this Dev build "
                      "(and the Release check fails if one is extracted there), so the list may be stale:")
                for k in unseen:
                    print(f"  {k!r}")
        tables = [
            (args.catalog, committed, synced),
            (args.infoplist_catalog, *sync_seeded_table(args.infoplist_catalog, info_seed, info_plist_comment)),
        ]
        # No app declares NSServices today, so there is no seed; skip the ServicesMenu catalog
        # rather than writing an empty one, unless a stale committed file still exists to reconcile.
        if services_seed or args.servicesmenu_catalog.exists():
            tables.append((
                args.servicesmenu_catalog,
                *sync_seeded_table(args.servicesmenu_catalog, services_seed, services_menu_comment),
            ))
        retained = []
        if dev and args.update:
            # A partial repair: add and update from the Dev extraction, remove nothing, and leave a
            # committed Dev-only entry exactly as committed (Dev extraction is not its authority).
            for k in DEV_ONLY_KEYS & set(committed["strings"]):
                synced["strings"][k] = copy.deepcopy(committed["strings"][k])
            for path, before, after in tables:
                retained += [(path, k) for k in keep_every_committed_key(before["strings"], after["strings"])]
        print(f"inputs: {len(files)} .stringsdata from {len(PRODUCTION_TARGETS)} production targets")
        print(f"What's New: {len(seed)} keys from {args.whats_new_source.name}")
        print(f"{args.info_plist.name}: {len(info_seed)} InfoPlist keys, {len(services_seed)} ServicesMenu keys")
        drifted, added, removed, changed = [], [], [], []
        for path, before, after in tables:
            a, r, c = diff(before, after)
            # The main catalog keeps its original report lines; the others name their table.
            name = "" if path == args.catalog else f"{path.stem} "
            prefix = "keys" if path == args.catalog else path.name
            print(f"{prefix}: committed {len(before['strings'])}, synced {len(after['strings'])}")
            for label, keys in (("added", a), ("removed", r), ("changed", c)):
                for k in keys:
                    print(f"  {label}: {name}{k!r}")
            if a or r or c:
                drifted.append((path, after))
            added += a
            removed += r
            changed += c
        # Completeness is judged on the synced catalogs, before either mode returns: --update
        # reports it (it never supplies a translation), --check fails on it.
        incomplete = False
        languages = sorted({lang for _, _, after in tables for entry in after["strings"].values()
                            for lang in entry.get("localizations", {}) if lang != after.get("sourceLanguage", "en")})
        for path, _, after in tables:
            report = incompleteness(after["strings"], after.get("sourceLanguage", "en"), languages)
            for lang, problems in report.items():
                incomplete = True
                print(f"INCOMPLETE: {path.name}: {lang}: {len(problems)} problem(s)")
                for key, reason in problems[:50]:
                    print(f"  {lang} {key!r}: {reason}")
                if len(problems) > 50:
                    print(f"  ... and {len(problems) - 50} more")
        for path, _, after in tables:
            stale = sorted(k for k, e in after["strings"].items() if e.get("extractionState") == "stale")
            if stale:
                print(f"STALE: {path.name}: {len(stale)} key(s) gone from the source, kept with their "
                      "translations for review; reuse those translations for the new wording, then delete each by hand:")
                for key in stale:
                    print(f"  {key!r}")
        if not languages:
            print("translations: no language beyond English yet")
        elif not incomplete:
            print(f"translations complete: {', '.join(sorted(languages))}")
        if dev_only_leak:
            print(f"DEV_ONLY_KEYS LEAK: {len(dev_only_leak)} key(s) listed as Dev-only are in this Release "
                  "extraction; remove them from DEV_ONLY_KEYS in scripts/lib/l10n-catalog-sync.sh:")
            for k in dev_only_leak:
                print(f"  {k!r}")
        if args.update:
            for path, after in drifted:
                write_catalog(path, after)
                print(f"updated {path}")
            if not drifted:
                print("catalog already in sync")
            if dev:
                if retained:
                    print(f"KEPT: {len(retained)} committed key(s) this Dev build does not extract, left unchanged "
                          "with their translations; a Dev update never removes (CI's Release check reports removals):")
                    for path, key in retained[:50]:
                        print(f"  {path.name}: {key!r}")
                    if len(retained) > 50:
                        print(f"  ... and {len(retained) - 50} more")
                print("This was a partial repair from a Dev build: it does not show Release equivalence; "
                      "CI's Release check stays the authority.")
            if incomplete:
                print("the translations above are incomplete; --update never supplies them, and --check fails until they are added")
            return 0
        if incomplete:
            print("INCOMPLETE: add or review the translations listed above and mark them translated "
                  "(interface-localization.md RULE: new-or-changed-ui-text-updates-the-catalog).")
        if drifted:
            print(f"DRIFT: {len(added)} added, {len(removed)} removed, {len(changed)} changed. To add and update "
                  "keys from your Dev build (scripts/build-dev-app.sh writes .derivedData/Dev/ew-l10n-receipt.json), "
                  "run scripts/lib/l10n-catalog-sync.sh --update --configuration Dev --derived-data .derivedData/Dev "
                  "--expect-inputs \"$(python3 scripts/lib/l10n-build-receipt.py input-digest --repo . "
                  "--configuration Dev | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"input_digest\"])')\" "
                  "and commit the changed catalogs in Sources/EnviousWispr/Resources/. A Dev update never removes a key: "
                  f"removals come from CI's Release report, or, on Xcode {PINNED_XCODE_BUILD}: xcodebuild build "
                  "-project EnviousWispr.xcodeproj -scheme EnviousWispr-Release -configuration Release "
                  "-derivedDataPath .derivedData/L10n -destination 'generic/platform=macOS', then "
                  "scripts/lib/l10n-catalog-sync.sh --update --derived-data .derivedData/L10n --configuration Release.")
            return 1
        if incomplete or dev_only_leak:
            return 1
        print("catalog in sync")
        return 0
    except Refused as error:
        print(f"REFUSED: {error}", file=sys.stderr)
        return 2
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"REFUSED: {error}", file=sys.stderr)
        return 2
    finally:
        if snapshot is not None:
            snapshot.cleanup()


sys.exit(main(sys.argv[2:]))
PY
