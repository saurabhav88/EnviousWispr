#!/usr/bin/env python3
"""Generate the ordinary English word list the spoken email rule uses (#5620).

The rule must tell "priya at northwind.com" (a mailbox) from "register at northwind.com" (a
website). One of its clues is that the word before "at" is not an ordinary English word.

Source: SCOWL 2020.12.07 (Kevin Atkinson), from the same project as VarCon. The tarball is pinned
by SHA-256 below; a changed download fails loudly instead of silently changing the rule.

  R1  Only the `words` lists: the names, capitals and abbreviations lists are left out, so a first
      name stays a word the list does not know.
  R2  Only levels up to 70 ("can be found in the dictionary"), the level the bundled British
      spelling table also uses.
  R3  Every dialect and accepted variant, but not `variant_2`/`variant_3` of the shared list.
  R4  Only plain a-z words, lower-cased, one per line, sorted by byte so the app can search the
      file without loading it into a set.
  R5  `NEWER_WORDS`: ordinary words people say before a website that the 2020 lists do not have.

Usage:
  scripts/generate-ordinary-words.py              # rewrite the committed list
  scripts/generate-ordinary-words.py --self-test  # regenerate in memory, byte-compare
"""

import hashlib
import io
import re
import sys
import tarfile
import urllib.request
from pathlib import Path

SCOWL_URL = (
    "https://sourceforge.net/projects/wordlist/files/SCOWL/2020.12.07/"
    "scowl-2020.12.07.tar.gz/download"
)
SCOWL_SHA256 = "5587667caa20c4891390c2d42dbb4d5c4c3f41bee77af1457ece3ba23fb859cc"
MAX_LEVEL = 70
LIST_FILE = re.compile(r"scowl-2020\.12\.07/final/(?P<dialect>[a-z_0-9]+)-words\.(?P<level>\d+)")
REFUSED_DIALECTS = {"variant_2", "variant_3"}
NEWER_WORDS = (
    "app apps blog changelog crypto emoji login onboarding paywall ping podcast repost roadmap "
    "selfie signup tweet vlog webinar webmail wifi"
).split()

ROOT = Path(__file__).resolve().parent.parent
OUTPUT = ROOT / "Sources/EnviousWisprPostProcessing/Resources/ordinary-words.txt"


def fetch_scowl() -> bytes:
    with urllib.request.urlopen(SCOWL_URL, timeout=60) as response:
        blob = response.read()
    digest = hashlib.sha256(blob).hexdigest()
    if digest != SCOWL_SHA256:
        sys.exit(f"SCOWL download hash {digest} != pinned {SCOWL_SHA256}; refusing to generate")
    return blob


def build_list(blob: bytes) -> str:
    words = set(NEWER_WORDS)
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as archive:
        for member in archive:
            match = LIST_FILE.fullmatch(member.name)
            if not match or int(match["level"]) > MAX_LEVEL or match["dialect"] in REFUSED_DIALECTS:
                continue
            for line in archive.extractfile(member).read().decode("latin-1").splitlines():
                word = line.strip()
                if word.isascii() and word.isalpha():
                    words.add(word.lower())
    if len(words) < 100_000:
        sys.exit(f"only {len(words)} words; the archive layout is not the pinned one")
    return "\n".join(sorted(words)) + "\n"


def main() -> int:
    text = build_list(fetch_scowl())
    count = text.count("\n")
    if "--self-test" in sys.argv[1:]:
        if OUTPUT.read_text(encoding="ascii") != text:
            print(f"SELF-TEST FAIL: {OUTPUT} differs from a fresh generation")
            return 1
        print(f"SELF-TEST PASS: {count} words, committed list matches the pinned source")
        return 0
    OUTPUT.write_text(text, encoding="ascii")
    print(f"wrote {count} words to {OUTPUT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
