#!/usr/bin/env python3
"""Do reference/settings-map.json's exported interface strings match the catalog? (#4618, #5106)

  settings-map-fingerprint.py check [--root DIR]
  settings-map-fingerprint.py --self-test

The committed Settings Map copies every catalog-backed title and description in
four languages (`source: "resource"`, with its catalog `key`).
SettingsMapExportSyncTests (`committedMatchesFreshExport`) owns staleness: it
fails a full run whenever a fresh export differs from the committed file. This
is its fast string-level preflight, run before the long lane by
scripts/xcode-test.sh, so a changed Settings string costs a re-export instead of
a wasted 15-minute run. It compares only the strings the map exports, so a PR
that changes some other interface string never makes the map stale (#5106; the
whole-catalog SHA-256 it replaced made every UI-string PR rewrite the map).

The resolution ports SettingsMapExportTests.resolve: the English template is the
catalog's `en` value, else the key; a placeholder template is matched against
the exported English to recover its indexed arguments, which fill the other
language's template. Exit 0 current, 1 stale (prints the fix), 2 could not tell
(an unreadable file, or a catalog form this port does not support).

Known limit, shared with the whole-catalog digest it replaced: an interpolated
argument comes from code (for example a model's display name), not the catalog,
so it is taken from the export; a code-side rename is caught by the full run's
SettingsMapExportSyncTests, not here.
"""

import argparse
import json
from pathlib import Path
import re
import sys
import tempfile

CATALOG = "Sources/EnviousWispr/Resources/Localizable.xcstrings"
MAP = "reference/settings-map.json"
LANGUAGES = ("en", "de", "es", "fr")
# SettingsMapExportTests.placeholder
PLACEHOLDER = re.compile(r"%(?:\d+\$)?(?:@|l{0,2}[duxXf]|s)")


class Unsupported(Exception):
    """A catalog form the port does not reproduce; the Swift export stays the judge."""


def argument_indexes(template):
    """SettingsMapExportTests.argumentIndexes: the 1-based argument each placeholder names."""
    indexes, following = [], 0
    for match in PLACEHOLDER.finditer(template):
        token = match.group(0)
        if "$" in token:
            indexes.append(int(token[1:token.index("$")]))
        else:
            following += 1
            indexes.append(following)
    return indexes


def pattern(template):
    return "(.+?)".join(re.escape(part) for part in PLACEHOLDER.split(template))


def matches(text, template):
    return re.fullmatch(pattern(template), text) is not None


def capture(text, template):
    match = re.fullmatch(pattern(template), text)
    if match is None:
        return None
    return {index: match.group(position + 1) for position, index in enumerate(argument_indexes(template))}


def fill(template, arguments):
    result, rest = "", template
    for index in argument_indexes(template):
        match = PLACEHOLDER.search(rest)
        if match is None:
            break
        result += rest[:match.start()] + arguments.get(index, match.group(0))
        rest = rest[match.end():]
    return result + rest


def catalog_value(entry, language):
    """The language's plain string value, None if absent; Unsupported for other forms."""
    localization = (entry.get("localizations") or {}).get(language)
    if localization is None:
        return None
    if not isinstance(localization, dict) or set(localization) - {"stringUnit"}:
        raise Unsupported(f"{language} uses {sorted(set(localization) - {'stringUnit'})}")
    value = (localization.get("stringUnit") or {}).get("value")
    if not isinstance(value, str) or value == "":
        raise Unsupported(f"{language} has no string value")
    return value


def expected(entry, key, english, language):
    """What a fresh export writes for `language`, or the reason it cannot be derived."""
    english_template = catalog_value(entry, "en") or key
    if language == "en":
        return english_template if not PLACEHOLDER.search(english_template) else None
    template = catalog_value(entry, language)
    if template is None:
        return f"<no {language} entry>"
    if not PLACEHOLDER.search(template):
        return template
    arguments = capture(english, english_template)
    if arguments is None:
        raise Unsupported(f"cannot recover the arguments of {key!r} from {english!r}")
    return fill(template, arguments)


def resource_fields(node, path="nodes"):
    if isinstance(node, dict):
        if node.get("source") == "resource":
            yield path, node
            return
        for name, child in node.items():
            yield from resource_fields(child, f"{path}.{name}")
    elif isinstance(node, list):
        for position, child in enumerate(node):
            yield from resource_fields(child, f"{path}[{position}]")


def compare(document, strings):
    """(mismatches, unsupported) across every exported resource field."""
    mismatches, unsupported, fields = [], [], 0
    for path, field in resource_fields(document["nodes"]):
        fields += 1
        key = field.get("key")
        if field.get("catalog") != CATALOG or field.get("table") != "Localizable":
            unsupported.append(f"{path}: catalog {field.get('catalog')!r} table {field.get('table')!r}")
            continue
        entry = strings.get(key)
        if not isinstance(entry, dict):
            mismatches.append(f"{path}: key {key!r} is no longer in the catalog")
            continue
        english = field.get("en")
        for language in LANGUAGES:
            exported = field.get(language)
            if not isinstance(exported, str):
                mismatches.append(f"{path}: no exported {language} text for {key!r}")
                continue
            try:
                want = expected(entry, key, english, language)
            except Unsupported as reason:
                unsupported.append(f"{path} {language}: {reason}")
                continue
            if language == "en" and want is None:
                ok = matches(exported, catalog_value(entry, "en") or key)
            else:
                ok = exported == want
            if not ok:
                mismatches.append(f"{path} {language}: exported {exported!r}, catalog now gives {want!r} "
                                  f"for {key!r}")
    if fields == 0:
        raise ValueError("the map exports no catalog-backed strings")
    return mismatches, unsupported, fields


def check(root):
    try:
        document = json.loads((root / MAP).read_text())
        strings = json.loads((root / CATALOG).read_text())["strings"]
        mismatches, unsupported, fields = compare(document, strings)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, re.error) as error:
        print(f"==> settings-map strings: COULD NOT CHECK ({error})", file=sys.stderr)
        return 2
    if mismatches:
        for line in mismatches[:10]:
            print(f"ERROR: {line}", file=sys.stderr)
        print(f"ERROR: {MAP} is stale: {len(mismatches)} exported string(s) differ from {CATALOG}; "
              "SettingsMapExportSyncTests would fail the full run.", file=sys.stderr)
        print("       Fix: scripts/settings-map/export.sh   (re-exports the map; commit both reference/settings-map.* files)",
              file=sys.stderr)
        return 1
    if unsupported:
        print(f"==> settings-map strings: COULD NOT CHECK {len(unsupported)} field(s); first: {unsupported[0]}",
              file=sys.stderr)
        return 2
    print(f"==> settings-map strings: current ({fields} exported fields)")
    return 0


def self_test():
    def field(key, en, de, es, fr):
        return {"catalog": CATALOG, "table": "Localizable", "source": "resource",
                "key": key, "en": en, "de": de, "es": es, "fr": fr}

    def unit(value):
        return {"stringUnit": {"state": "translated", "value": value}}

    def catalog(**overrides):
        strings = {
            "Plain": {"localizations": {"de": unit("Schlicht"), "es": unit("Simple"), "fr": unit("Simple")}},
            "Why use %@": {"localizations": {"de": unit("Warum %@ verwenden?"),
                                             "es": unit("Por qué usar %@"), "fr": unit("Pourquoi utiliser %@")}},
            "%1$@ then %2$@": {"localizations": {"en": unit("%1$@ then %2$@"), "de": unit("%2$@ vor %1$@"),
                                                 "es": unit("%1$@ y %2$@"), "fr": unit("%1$@ puis %2$@")}},
            "Unrelated": {"localizations": {"de": unit("Egal")}},
        }
        strings.update(overrides)
        return {"sourceLanguage": "en", "strings": strings}

    document = {"fingerprints": {}, "nodes": [
        {"title": field("Plain", "Plain", "Schlicht", "Simple", "Simple"),
         "children": [{"description": field("Why use %@", "Why use S1-mini", "Warum S1-mini verwenden?",
                                            "Por qué usar S1-mini", "Pourquoi utiliser S1-mini")}]},
        {"title": field("%1$@ then %2$@", "A then B", "B vor A", "A y B", "A puis B")},
        {"title": {"source": "verbatim", "text": "Ignored"}},
    ]}
    cases = []
    with tempfile.TemporaryDirectory(prefix="ew-map-strings-") as name:
        root = Path(name)
        (root / CATALOG).parent.mkdir(parents=True)
        (root / MAP).parent.mkdir(parents=True)

        def run(label, strings, want, doc=document):
            (root / CATALOG).write_text(json.dumps(strings))
            (root / MAP).write_text(json.dumps(doc))
            cases.append((label, check(root), want))

        base = catalog()
        run("current", base, 0)
        run("unrelated string changed", catalog(Unrelated={"localizations": {"de": unit("Anders")}}), 0)
        run("new unrelated string", catalog(Brand_new={}), 0)
        run("plain German changed", catalog(Plain={"localizations": {
            "de": unit("Einfach"), "es": unit("Simple"), "fr": unit("Simple")}}), 1)
        run("German placeholder template changed (r2 control)", catalog(**{"Why use %@": {"localizations": {
            "de": unit("%@ verwenden?"), "es": unit("Por qué usar %@"), "fr": unit("Pourquoi utiliser %@")}}}), 1)
        run("English value added", catalog(Plain={"localizations": {
            "en": unit("Plainer"), "de": unit("Schlicht"), "es": unit("Simple"), "fr": unit("Simple")}}), 1)
        run("exported key removed", {"strings": {k: v for k, v in base["strings"].items() if k != "Plain"}}, 1)
        run("French entry removed", catalog(Plain={"localizations": {
            "de": unit("Schlicht"), "es": unit("Simple")}}), 1)
        run("plural variation", catalog(Plain={"localizations": {
            "de": {"variations": {"plural": {}}}, "es": unit("Simple"), "fr": unit("Simple")}}), 2)
        run("no exported strings", base, 2, {"nodes": []})
        (root / MAP).unlink()
        cases.append(("no map", check(root), 2))
    failed = [f"{label}: exit {got}, expected {want}" for label, got, want in cases if got != want]
    for line in failed:
        print("SELF-TEST FAIL: " + line, file=sys.stderr)
    print(f"==> settings-map-fingerprint self-test: {len(cases) - len(failed)}/{len(cases)} passed")
    return 1 if failed else 0


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("check")
    run.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent.parent)
    opts = parser.parse_args()
    return check(opts.root)


if __name__ == "__main__":
    sys.exit(main())
