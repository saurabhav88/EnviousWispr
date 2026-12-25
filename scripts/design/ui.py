#!/usr/bin/env python3
"""One lookup for everything about the macOS app's screens (#4506). Written for agents.

It stores no facts. Every answer is read at call time from the owners in THIS checkout, so it
cannot go out of date on its own:
- DESIGN.md: rules, tokens, Approved parts
- design/atlas/: pictures, inventory.md, HTML parts (atlas.json names the Swift view of each picture)
- reference/settings-map.json: every place in the Settings window, with its on-screen words
- Sources/, Tests/: the views, what they draw, their words, their tests
- the product catalog (founder decisions), when this Mac has it

Usage:
  scripts/design/ui.py                    the rules, the parts and the screens, on one page
  scripts/design/ui.py <words>            find a screen, part, setting, token or on-screen text
  scripts/design/ui.py <exact name>       the full card: a Swift view, a part, a token, a picture id,
                                          a setting id, a DESIGN.md heading, or a path ending in .swift
  scripts/design/ui.py --check            exit 1 when an owner names something that no longer exists
  scripts/design/ui.py --self-test        prove the reader on the real owners

Exit codes: 0 answered, 1 nothing found or a failed check, 2 an owner could not be read.
"""

from __future__ import annotations

import json
import math
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BOOK = REPO / "DESIGN.md"
ATLAS = REPO / "design/atlas"
SETTINGS_MAP = REPO / "reference/settings-map.json"
APP = "Sources/EnviousWisprAppKit"
CATALOG = Path.home() / ".claude/knowledge/enviouswispr/catalog.db"

DECL = re.compile(r"^(?P<ind>\s*)(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|private|fileprivate|internal|final|nonisolated)\s+)*"
                  r"(?P<kind>struct|class|enum)\s+(?P<name>\w+)(?P<rest>.*)$")
# What makes a type part of the look: it draws, styles or arranges something on screen.
DRAWS = re.compile(r"\b(View|ViewModifier|Layout|(?:Insettable)?Shape|ShapeStyle|(?:Primitive)?ButtonStyle"
                   r"|(?:Toggle|Menu|Label|TextField|Picker|ProgressView|GroupBox|DisclosureGroup)Style"
                   r"|NSView(?:Controller)?Representable|NSView|NSTextView|NSWindow|NSPanel)\b")
# A type name that is being made: `Name(`, `Name {` or `Name<T>(`. A constant (`Name.height`) is not.
MAKES = re.compile(r"\b([A-Z]\w+)(?:<[^>\n]*>)?\s*[({]")
COMMENT_ARGUMENT = re.compile(r'comment:\s*(?:StaticString\()?"(?:[^"\\\n]|\\.)*"(?:\s*\+\s*"(?:[^"\\\n]|\\.)*")*')
SCOPE = re.compile(r"\b(?P<kind>struct|class|enum|actor|extension|protocol|func|var|let|init|case)\b\s*(?P<name>\w*)")
TYPES = {"struct", "class", "enum", "actor", "extension", "protocol"}
WORD = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+")
TEXT = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
TOKEN_USE = re.compile(r"\.(st[A-Z]\w+|ob[A-Z]\w+|firstRun\w+|pill[A-Z]\w+)|\b((?:SettingsLayout|DesignRadius|DesignSpacing|DesignMotion|SettingsHover)\.\w+)")
STOP = {"the", "a", "an", "of", "in", "on", "to", "for", "and", "or", "is", "it", "with", "where", "what",
        "how", "app", "page", "screen", "view", "button", "settings", "my", "our"}


class OwnerError(Exception):
    """An owner file is missing or does not parse. Never answered with an empty result."""


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as error:
        raise OwnerError(f"{path}: {error}") from error


def run(*args: str) -> str:
    result = subprocess.run(args, cwd=REPO, capture_output=True, text=True)
    # git grep exits 1 for "no match", which is an answer; anything above is a failure.
    if result.returncode > 1:
        raise OwnerError(f"{' '.join(args[:3])}: {result.stderr.strip()[:200]}")
    return result.stdout


def clip(text: str, limit: int) -> str:
    text = " ".join(text.split())
    return text if len(text) <= limit else text[: limit - 3].rstrip() + "..."


def uncommented(code: str) -> str:
    return "\n".join(line for line in code.split("\n") if not line.lstrip().startswith("//"))


def words(text: str) -> list[str]:
    found = [w.lower() for w in WORD.findall(text)]
    return [w[:-1] if len(w) > 3 and w.endswith("s") and not w.endswith("ss") else w for w in found]


# ---------------------------------------------------------------- owners


class Code:
    """Swift views of the app, read from the working tree (uncommitted edits included)."""

    def __init__(self) -> None:
        listed = run("git", "ls-files", "-co", "--exclude-standard", "--", APP).split("\n")
        self.text: dict[str, str] = {}
        self.views: dict[str, dict] = {}
        for path in sorted({p for p in listed if p.endswith(".swift")}):
            try:
                text = (REPO / path).read_text(encoding="utf-8")
            except FileNotFoundError:
                continue  # listed by git, deleted in the working tree
            self.text[path] = text
            if DRAWS.search(text):
                self._declare(path, text.split("\n"))
        if not self.views:
            raise OwnerError(f"{APP}: no Swift view found")
        self.by_file: dict[str, list[dict]] = {}
        for view in self.views.values():
            self.by_file.setdefault(view["file"], []).append(view)
        # The larger pages live mostly in extensions, often in files of their own.
        self.extensions: dict[str, list[tuple[str, str]]] = {}
        for path, text in self.text.items():
            if "extension " in text:
                for match in re.finditer(r"^extension (\w+)\b.*?^}", text, re.MULTILINE | re.DOTALL):
                    if match[1] in self.views:
                        self.extensions.setdefault(match[1], []).append((path, match[0]))
        self.pieces = [piece for path, text in self.text.items() if "some View" in text for piece in self._pieces(path, text)]

    def _pieces(self, path: str, text: str) -> list[dict]:
        """The named parts of a page: every `var` or `func` that returns `some View`, except `body`."""
        lines, found = text.split("\n"), []
        for hit in re.finditer(r"\bsome View\b", text):
            before = text[max(0, hit.start() - 700): hit.start()]
            made = list(re.finditer(r"\b(?:var|func)\s+(\w+)", before))
            if not made or made[-1][1] in ("body", "makeBody") or "}" in before[made[-1].end():]:
                continue
            line = text.count("\n", 0, hit.start() - len(before) + made[-1].start()) + 1
            if lines[line - 1].lstrip().startswith("//") or (found and found[-1]["line"] == line):
                continue
            found.append({"name": made[-1][1], "file": path, "line": line, "view": self.enclosing(path, line)[1], "note": self._note(lines, line - 1)})
        return found

    @staticmethod
    def _note(lines: list[str], index: int) -> str:
        note, above = [], index - 1
        while above >= 0 and lines[above].strip().startswith(("///", "@")):
            if lines[above].strip().startswith("///"):
                note.insert(0, lines[above].strip()[3:].strip())
            above -= 1
        return " ".join(note)

    def enclosing(self, path: str, line: int) -> tuple[str, str, int]:
        """(member, type, line of the member) around a line. swift-format's indentation is the structure."""
        lines = self.text[path].split("\n")
        limit = len(lines[line - 1]) - len(lines[line - 1].lstrip())
        # `var title: String { "Save" }` is its own member; an outer one, when there is one, replaces it.
        own = SCOPE.match(re.sub(r"^(?:@\w+(?:\([^)]*\))?\s+|(?:private|fileprivate|public|internal|static|nonisolated|final|lazy)\s+)*", "", lines[line - 1].strip()))
        member, at = (own["name"] if own and own["kind"] not in TYPES else ""), line
        for index in range(line - 2, -1, -1):
            bare = lines[index].strip()
            if not bare or bare.startswith("//"):
                continue
            indent = len(lines[index]) - len(lines[index].lstrip())
            if indent >= limit:
                continue
            # `) -> Text {` and a lone `{` close a signature that began at the same indentation.
            limit = indent + 1 if bare[0] in "){}]" or bare.startswith("->") else indent
            scope = SCOPE.search(bare) if limit == indent else None
            if scope and scope["kind"] in TYPES:
                return member, scope["name"], at
            if scope:
                member, at = scope["name"] or "init", index + 1
        return member, "", at

    def drawn_words(self, phrase: str) -> list[str]:
        """Follow on-screen words from the text in the code to the piece of the page that draws them."""
        wanted, hits = phrase.lower(), []
        for path, text in self.text.items():
            if wanted not in text.lower():
                continue
            for number, line in enumerate(text.split("\n"), 1):
                if wanted in line.lower() and not line.lstrip().startswith("//"):
                    literals = [t.lower() for t in TEXT.findall(COMMENT_ARGUMENT.sub("", line))]
                    if wanted in literals or (" " in wanted and any(wanted in t for t in literals)):
                        hits.append((path, number, []))
        drawing = {(p["file"], p["line"]) for p in self.pieces}
        found: dict[tuple[str, int], str] = {}
        ends: dict[tuple[str, int], str] = {}
        seen = set()
        while hits and len(found) < 12:
            path, number, through = hits.pop(0)
            member, owner, at = self.enclosing(path, number)
            if (path, at) in seen or "/Debug/" in path:
                continue
            seen.add((path, at))
            text = f"{path}:{number} in {member or 'the file'}" + (f" of {owner}" if owner else "") + (f", through {' < '.join(through)}" if through else "")
            if member in ("body", "makeBody") or (path, at) in drawing:
                found[path, at] = text
                continue
            uses = self._uses(member, owner, path, at) if member and len(through) < 3 else []
            if uses and len(uses) <= 40:
                hits += [(p, n, [member, *through]) for p, n in uses]
            elif not through:
                ends[path, at] = text + " (not followed to a view)"
        return list(found.values()) or list(ends.values())[:6]

    def _uses(self, member: str, owner: str, path: str, at: int) -> list[tuple[str, int]]:
        # A long name after a dot is the same thing anywhere. A short one (`label`, `copy`) counts only
        # inside its own type or after the type's name. `name:` is an argument label, never a use.
        word = re.escape(member)
        dotted = re.compile(rf"\.{word}\b" if len(member) >= 10 else rf"\b(?:Self|self|{re.escape(owner) or 'Self'})\.{word}\b")
        bare = re.compile(rf"(?<!\.)\b{word}\b(?!\s*:)")
        found = []
        for other, text in self.text.items():
            if member not in text:
                continue
            for number, line in enumerate(text.split("\n"), 1):
                if member not in line or (other, number) == (path, at) or line.lstrip().startswith("//"):
                    continue
                code = TEXT.sub("", line)
                own = dotted.search(code)
                # `self.` and a bare name belong to the type they are written in.
                if own and (len(member) >= 10 or (owner and own[0].startswith(owner + "."))):
                    found.append((other, number))
                elif (own or bare.search(code)) and self.enclosing(other, number)[1] == owner and (owner or other == path):
                    found.append((other, number))
        return found

    def _declare(self, path: str, lines: list[str]) -> None:
        for index, line in enumerate(lines):
            if "struct " not in line and "class " not in line and "enum " not in line:
                continue
            match = DECL.match(line)
            if not match:
                continue
            head = match["rest"]
            probe = index
            while "{" not in head and probe + 1 < len(lines) and probe < index + 4:
                probe += 1
                head += " " + lines[probe].strip()
            head = head.split("{")[0]
            if ":" not in head or not DRAWS.search(head):
                continue
            # swift-format closes a declaration with a brace at its own indentation.
            close = match["ind"] + "}"
            end = next((i for i in range(probe, len(lines)) if lines[i].rstrip() == close), len(lines) - 1)
            self.views.setdefault(match["name"], {
                "name": match["name"], "file": path, "line": index + 1, "end": end + 1,
                "note": self._note(lines, index), "body": "\n".join(lines[index:end + 1])})

    def body(self, view: dict) -> str:
        """The view's own code plus its extensions, which hold much of the larger pages."""
        if "full" not in view:
            extra = self.extensions.get(view["name"], [])
            view["full"] = "\n".join([view["body"], *(code for _, code in extra)])
            view["files"] = sorted({view["file"], *(path for path, _ in extra)})
        return view["full"]

    def draws(self, view: dict) -> list[str]:
        seen: list[str] = []
        for name in MAKES.findall(uncommented(self.body(view))):
            if name in self.views and name != view["name"] and name not in seen:
                seen.append(name)
        return seen

    def drawn_by(self, name: str) -> list[str]:
        call = re.compile(rf"\b{re.escape(name)}(?:<[^>\n]*>)?\s*[({{]")
        found = []
        for other in self.views.values():
            if other["name"] != name and name in other["body"] and call.search(uncommented(other["body"])):
                found.append(other["name"])
        for owner, extra in self.extensions.items():
            if owner != name and owner not in found and any(name in code and call.search(uncommented(code)) for _, code in extra):
                found.append(owner)
        return found

    def declaration(self, name: str) -> str | None:
        """`file:line` of any type, function or property with this name."""
        if name in self.views:
            return f"{self.views[name]['file']}:{self.views[name]['line']}"
        find = re.compile(rf"\b(?:struct|class|enum|protocol|func|var|let|typealias|case)\s+{re.escape(name)}\b")
        best = None
        for path, text in self.text.items():
            if name not in text:
                continue
            match = find.search(text)
            if match:
                place = f"{path}:{text.count(chr(10), 0, match.start()) + 1}"
                if "generated" not in path:
                    return place
                best = best or place
        return best


class Book:
    def __init__(self) -> None:
        text = read(BOOK)
        block = re.search(r"^```json design-tokens\n(.*?)^```$", text, re.MULTILINE | re.DOTALL)
        if not block:
            raise OwnerError("DESIGN.md: no values block")
        try:
            values = json.loads(block[1])
        except json.JSONDecodeError as error:
            raise OwnerError(f"DESIGN.md values block: {error}") from error
        self.tokens: dict[str, dict] = {}
        for family in ("colors", "fonts", "layout", "motion"):
            for name, value in values.get(family, {}).items():
                self.tokens[name] = {"family": family, **(value if isinstance(value, dict) else {"value": value})}
        prose = text[: block.start()] + text[block.end():]
        self.sections = {m[1]: m[2].strip() for m in re.finditer(r"^## (.+?)\n(.*?)(?=^## |\Z)", prose, re.MULTILINE | re.DOTALL)}
        self.lines: list[tuple[int, str, str]] = []  # (line in DESIGN.md, section, text), without the values block
        self.heading: dict[str, int] = {}
        title, first, last = "", text.count("\n", 0, block.start()) + 1, text.count("\n", 0, block.end()) + 1
        self.token_line = {}
        for number, line in enumerate(text.split("\n"), 1):
            if first <= number <= last:
                named = re.match(r'\s*"([\w.]+)":', line)
                if named and named[1] in self.tokens:
                    self.token_line.setdefault(named[1], number)
            elif line.startswith("## "):
                title = line[3:].strip()
                self.heading[title] = number
            elif line.strip() and title:
                self.lines.append((number, title, line.strip()))
        rows = {line: number for number, _, line in self.lines}
        self.parts: list[dict] = []
        for row in self.sections.get("Approved parts", "").split("\n"):
            cells = [c.strip() for c in row.strip().strip("|").split(" | ")]
            if not row.startswith("| ") or len(cells) != 3 or cells[0] == "Part":
                continue
            spans = re.findall(r"`([^`]+)`", re.sub(r"\([^()]*`[^`]*\.swift`[^()]*\)", "", cells[0]))
            names = [re.match(r"\.?(\w+)", s)[1] for s in spans if re.match(r"\.?[a-zA-Z]*[A-Z]\w*(?:\(|$)", s)]
            self.parts.append({"names": names, "title": re.sub(r"\([^()]*\.swift[^()]*\)", "", cells[0]).strip(),
                               "use": cells[1], "never": cells[2], "line": rows.get(row.strip(), 0)})
        if not self.parts or not self.tokens:
            raise OwnerError("DESIGN.md: no parts or no tokens could be read")
        self.part_of = {name: part for part in self.parts for name in part["names"]}

    def rules(self) -> list[tuple[str, str]]:
        """Every rule that opens with a bold lead, so the short page cannot disagree with the book."""
        found = []
        for title, body in self.sections.items():
            if title in ("Approved parts", "Values"):
                continue
            for line in body.split("\n"):
                match = re.match(r"\s*(?:[-*]|\d+\.) +\*\*(.+?)\*\*(.*)", line)
                if match:
                    found.append((title, f"{match[1]}{match[2]}".replace("**", "")))
        return found


class Atlas:
    def __init__(self) -> None:
        try:
            self.pictures = json.loads(read(ATLAS / "atlas.json"))["pictures"]
        except (json.JSONDecodeError, KeyError) as error:
            raise OwnerError(f"atlas.json: {error}") from error
        text = read(ATLAS / "inventory.md")
        self.notes = {m[1]: m[2].strip() for m in re.finditer(r"^## (\S+)\n(.*?)(?=^#{1,3} |\Z)", text, re.MULTILINE | re.DOTALL)}
        self.html = []
        for path in sorted((ATLAS / "parts").glob("*.html")):
            for match in re.finditer(r"<!-- part: ([a-z0-9-]+) \| ([^|]+) \| ([^|]+) \| ([^ ]+) -->", read(path)):
                self.html.append({"id": match[1], "title": match[2], "swift": match[3], "file": f"design/atlas/parts/{path.name}"})

    def files(self, picture: dict) -> list[str]:
        return [f"design/atlas/pictures/{picture['id']}-{look}.png" for look in picture.get("appearances", ["light", "dark"])]

    def of_view(self, name: str) -> list[dict]:
        return [p for p in self.pictures if p.get("view") == name]


class Settings:
    def __init__(self) -> None:
        try:
            self.nodes = {n["id"]: n for n in json.loads(read(SETTINGS_MAP))["nodes"]}
        except (json.JSONDecodeError, KeyError) as error:
            raise OwnerError(f"settings-map.json: {error}") from error

    @staticmethod
    def title(node: dict, language: str = "en") -> str:
        return node["title"].get(language) or node["title"].get("text") or f"({node['id']}, named while running)"

    def path(self, node: dict) -> str:
        chain = [self.title(self.nodes[i]) for i in node["context"][1:] if i in self.nodes]
        return " > ".join([*chain, self.title(node)])


class Everything:
    def __init__(self) -> None:
        self.code, self.book, self.atlas, self.settings = Code(), Book(), Atlas(), Settings()


# ---------------------------------------------------------------- cards


def changes_since(picture: str, files: list[str]) -> list[str]:
    """Commits that touched the view after its picture was taken, plus uncommitted edits."""
    shot = run("git", "log", "-1", "--format=%H", "--", picture).strip()
    if not shot:
        return []
    later = [line for line in run("git", "log", "--format=%cs %s", f"{shot}..HEAD", "--", *files).split("\n") if line]
    if run("git", "status", "--porcelain", "--", *files).strip():
        later.insert(0, "uncommitted edits in this checkout")
    return later


def drawer(e: Everything, name: str) -> str | None:
    """Where the code behind a picture is: the app, or the photo test's own sheets."""
    sheet = f"Tests/EnviousWisprTests/Design/{name}.swift"
    return e.code.declaration(name) or (sheet if (REPO / sheet).exists() else None)


def picture_lines(e: Everything, picture: dict, note_limit: int) -> list[str]:
    out = [f"PICTURE {picture['id']} ({picture['title']}): " + "  ".join(e.atlas.files(picture))]
    view = e.code.views.get(picture.get("view", ""))
    if view:
        e.code.body(view)
        later = changes_since(e.atlas.files(picture)[0], view["files"])
        if later:
            out.append(f"  MAY BE OLD: {len(later)} change(s) to its view after the picture. Trust the code. Latest: " + clip("; ".join(later[:2]), 200))
    elif picture.get("view") and drawer(e, picture["view"]):
        out.append(f"  DRAWN BY {picture['view']} ({drawer(e, picture['view'])})")
    elif picture.get("view"):
        out.append(f"  BROKEN LINK: atlas.json names the view {picture['view']}, which is not in the code. Fix atlas.json.")
    note = e.atlas.notes.get(picture["id"])
    if note:
        out.append("  " + clip(note, note_limit))
    return out


def nearest_picture(e: Everything, name: str) -> tuple[list[str], dict] | None:
    """Walk up through the views that draw this one until one of them has a picture."""
    trail, seen = [[name]], {name}
    for _ in range(5):
        following = []
        for steps in trail:
            for parent in e.code.drawn_by(steps[-1]):
                if parent in seen:
                    continue
                seen.add(parent)
                shots = e.atlas.of_view(parent)
                if shots:
                    # A page can have many pictures: take the one whose name is closest to this view's.
                    near = set(words(" ".join(steps)))
                    return [*steps, parent], max(shots, key=lambda p: len(near & set(words(f"{p['id']} {p['title']}"))))
                following.append([*steps, parent])
        trail = following[:12]
    return None


def on_screen_text(body: str) -> list[str]:
    found = []
    for line in COMMENT_ARGUMENT.sub("", uncommented(body)).split("\n"):
        if "log(" in line or "Identifier(" in line or "systemName" in line:
            continue
        for text in TEXT.findall(line):
            sentence = " " in text.strip() and re.search(r"[A-Za-z]{2,}", text)
            if (sentence or re.fullmatch(r"[A-Z][a-z]+…?", text)) and text not in found:
                found.append(text)
    return found


def decisions_for(files: list[str], terms: list[str], limit: int) -> list[str]:
    if not CATALOG.exists():
        return ["(no product catalog on this Mac)"]
    try:
        with sqlite3.connect(f"file:{CATALOG}?mode=ro", uri=True) as db:
            rows = db.execute("SELECT d.decision_date, d.decision_text, e.file_path FROM decision d "
                              "JOIN evidence e USING (evidence_key) WHERE d.status = 'active' ORDER BY 1 DESC").fetchall()
    except sqlite3.Error as error:
        return [f"(the product catalog could not be read: {error})"]  # a Mac-only extra, so the rest still answers
    names = {os.path.basename(f) for f in files}
    direct = [r for r in rows if os.path.basename(r[2] or "") in names]
    spoken = [r for r in rows if r not in direct and terms and all(t in words(r[1]) for t in terms)]
    return [f"{date}: {clip(text, 220)}" for date, text, _ in (direct + spoken)[:limit]]


def view_card(e: Everything, name: str) -> list[str]:
    view = e.code.views[name]
    body = e.code.body(view)
    out = [f"VIEW {name}  {view['file']}:{view['line']}-{view['end']}"]
    if len(view["files"]) > 1:
        out.append("  also in: " + ", ".join(f for f in view["files"] if f != view["file"]))
    if view["note"]:
        out.append("  " + clip(view["note"], 360))
    if name in e.book.part_of:
        out += part_lines(e, e.book.part_of[name])
    parents = e.code.drawn_by(name)
    if parents:
        out.append("DRAWN BY: " + ", ".join(f"{p} ({place(e, p)})" for p in parents[:6]) + (f" and {len(parents) - 6} more" if len(parents) > 6 else ""))
    children = e.code.draws(view)
    parts = [c for c in children if c in e.book.part_of]
    calls = [n for n in e.book.part_of if n not in e.code.views and re.search(rf"\.{re.escape(n)}\b", body)]
    if parts or calls:
        out.append("APPROVED PARTS IT USES: " + ", ".join([*parts, *(f".{c}" for c in calls)]))
    own = [c for c in children if c not in parts]
    if own:
        out.append("OTHER VIEWS IT DRAWS: " + ", ".join(f"{c} ({place(e, c)})" for c in own[:14]) + (f" and {len(own) - 14} more" if len(own) > 14 else ""))
    pieces = [p for p in e.code.pieces if p["view"] == name]
    if pieces:
        out.append("ITS PIECES: " + ", ".join(f"{p['name']} ({os.path.basename(p['file'])}:{p['line']})" for p in pieces[:40]) + (f" and {len(pieces) - 40} more" if len(pieces) > 40 else ""))
    tokens = sorted({a or b for a, b in TOKEN_USE.findall(body)})
    if tokens:
        out.append("TOKENS: " + ", ".join(tokens[:24]) + (" ..." if len(tokens) > 24 else ""))
    texts = on_screen_text(body)
    if texts:
        out.append("WORDS IN ITS CODE: " + clip(" | ".join(texts), 700))
    shots = e.atlas.of_view(name)
    if shots:
        for shot in shots[:3]:
            out += picture_lines(e, shot, 900)
        if len(shots) > 3:
            out.append("  more pictures: " + ", ".join(s["id"] for s in shots[3:]))
    else:
        near = nearest_picture(e, name)
        if near:
            others = [p["id"] for p in e.atlas.of_view(near[0][-1]) if p is not near[1]]
            out.append("PICTURE: none of its own. It is drawn by " + " < ".join(near[0]) + ". The closest picture of that page, which may not show it:")
            out += picture_lines(e, near[1], 240)
            if others:
                out.append("  other pictures of that page: " + ", ".join(others[:10]))
        else:
            out.append("PICTURE: none. Read the Swift view; do not guess the look.")
    tests = [t for t in run("git", "grep", "-lwF", name, "--", "Tests").split("\n") if t]
    if tests:
        out.append("TESTS THAT NAME IT: " + ", ".join(os.path.basename(t) for t in tests[:10]) + (f" and {len(tests) - 10} more" if len(tests) > 10 else ""))
    chosen = decisions_for(view["files"], [], 6)
    if chosen:
        out.append("FOUNDER DECISIONS RECORDED FOR ITS FILE(S):")
        out += [f"  - {line}" for line in chosen]
    return out


def file_lines(e: Everything, path: str) -> list[str]:
    views, pieces = e.code.by_file.get(path, []), [p for p in e.code.pieces if p["file"] == path]
    if not views and not pieces:
        return [f"FILE {path} declares no SwiftUI view."]
    out = [f"FILE {path}"]
    for view in views:
        out.append(f"  view {view['name']}:{view['line']}-{view['end']} {clip(view['note'], 150)}".rstrip())
    for owner in dict.fromkeys(p["view"] for p in pieces):
        out.append(f"  pieces of {owner or 'this file'}: " + ", ".join(f"{p['name']}:{p['line']}" for p in pieces if p["view"] == owner))
    return out


def place(e: Everything, name: str) -> str:
    view = e.code.views[name]
    return f"{os.path.basename(view['file'])}:{view['line']}"


def part_lines(e: Everything, part: dict) -> list[str]:
    out = [f"APPROVED PART {part['title']} (DESIGN.md:{part['line']})", f"  USE FOR: {part['use']}", f"  NEVER INSTEAD: {part['never']}"]
    for name in part["names"]:
        where = e.code.declaration(name)
        if not where:
            out.append(f"  BROKEN LINK: {name} is not in the code. Fix the DESIGN.md row.")
            continue
        out.append(f"  {name}: {where}")
    copy = [h for h in e.atlas.html if any(re.search(rf"\b{re.escape(n)}\b", h["swift"]) for n in part["names"])]
    if copy:
        out.append("  FOR A MOCKUP: " + ", ".join(f"{h['id']} in {h['file']}" for h in copy[:4]))
    return out


def part_card(e: Everything, name: str) -> list[str]:
    out = part_lines(e, e.book.part_of[name])
    use = re.compile(rf"\b{re.escape(name)}\s*[({{]" if name in e.code.views or name[0].isupper() else rf"\.{re.escape(name)}\b")
    examples = []
    for path, text in e.code.text.items():
        if name not in text or "SettingsComponents" in path:
            continue
        lines = text.split("\n")
        for index, line in enumerate(lines):
            if use.search(line) and not re.search(r"\b(struct|func|class|extension|enum)\b|^\s*//", line):
                depth, end = 0, index
                for end in range(index, min(index + 18, len(lines))):
                    depth += sum(lines[end].count(c) for c in "({") - sum(lines[end].count(c) for c in ")}")
                    if depth <= 0:
                        break
                examples.append((len(lines), f"{path}:{index + 1}", lines[index: end + 1]))
                break
    out.append(f"  USED IN {len(examples)} other file(s).")
    for _, where, snippet in sorted(examples)[:1]:
        out += [f"  EXAMPLE {where}", *("    " + line for line in snippet)]
    return out


def token_line(name: str, token: dict) -> str:
    def color(value: list[float]) -> str:
        text = "#" + "".join(f"{round(c * 255):02x}" for c in value[:3])
        return text if value[3] == 1 else f"{text} at {round(value[3] * 100)}%"
    if token["family"] == "colors":
        shown = f"light {color(token['light'])}, dark {color(token['dark'])}"
    else:
        shown = ", ".join(f"{k} {v}" for k, v in token.items() if k not in ("family", "usage", "group", "note"))
    return f"{name}: {shown}. {clip(token.get('usage', ''), 160)}"


def setting_card(e: Everything, node: dict) -> list[str]:
    out = [f"SETTING {node['id']} ({node['kind']}): {e.settings.path(node)}"]
    out.append("  NAMES: " + " | ".join(f"{lang} {e.settings.title(node, lang)}" for lang in ("en", "de", "es", "fr")))
    if node.get("description") and node["description"].get("en"):
        out.append("  GREY LINE: " + node["description"]["en"])
    hits = [h for h in run("git", "grep", "-nwF", f".{node['id'].split('.')[-1]}", "--", APP).split("\n") if h]
    drawn = [h for h in hits if "/SettingsMap" not in h and "Search" not in h.split(":")[0]]
    if drawn:
        out.append("  IN THE CODE: " + ", ".join(sorted({":".join(h.split(":")[:2]) for h in drawn})[:5]))
    target = node.get("destination") or {}
    wanted = ".".join(filter(None, (target.get("page"), target.get("tab") or node.get("dictionaryTab"))))
    for picture in e.atlas.pictures:
        source = (picture.get("source") or {}).get("page", "")
        if wanted and (source == wanted or source.startswith(wanted + ".")):
            view = e.code.views.get(picture.get("view", ""))
            out.append(f"  DRAWN BY: {picture['view']} ({view['file']}:{view['line']})" if view else "  DRAWN BY: unknown")
            out += ["  " + line for line in picture_lines(e, picture, 200)]
            break
    return out


# ---------------------------------------------------------------- search


def rank(query: list[str], documents: dict[str, list[tuple[float, str]]], limit: int) -> list[str]:
    """Names of the best documents. A rare word counts for more, so a whole sentence is a fine query."""
    fields = {name: [(weight, set(words(text))) for weight, text in parts] for name, parts in documents.items()}
    seen = {word: sum(any(word in found for _, found in parts) for parts in fields.values()) for word in set(query)}
    scored = []
    for name, parts in fields.items():
        total = 0.0
        for word, count in seen.items():
            if count:
                total += math.log(1 + len(fields) / count) * max((weight for weight, found in parts if word in found), default=0)
        if total:
            scored.append((-total, len(name), name))
    scored.sort()
    return [name for total, _, name in scored[:limit] if total <= scored[0][0] * 0.45]


def view_words(e: Everything, view: dict) -> list[tuple[float, str]]:
    body = e.code.body(view)
    files = " ".join(Path(f).stem for f in view["files"])
    return [(3, view["name"]), (2, f"{files} {view['note']}"), (1.5, " ".join(TEXT.findall(body)))]


def search(e: Everything, phrase: str) -> list[str]:
    query = [w for w in words(phrase) if w not in STOP] or words(phrase)
    out: list[str] = []
    drawn = e.code.drawn_words(phrase) if len(phrase) > 2 else []
    if drawn:
        out += [f"WHERE THE WORDS {phrase!r} ARE DRAWN (followed by name; open the line to confirm)", *("  " + line for line in drawn)]
    pictures = rank(query, {p["id"]: [(3, f"{p['id']} {p['title']} {p.get('view', '')}"), (1.5, e.atlas.notes.get(p["id"], ""))] for p in e.atlas.pictures}, 5)
    views = rank(query, {name: view_words(e, view) for name, view in e.code.views.items()}, 5 if drawn else 10)
    pieces = rank(query, {str(i): [(3, p["name"]), (2, f"{p['note']} {p['view']}")] for i, p in enumerate(e.code.pieces)}, 5)
    parts = rank(query, {p["names"][0]: [(3, p["title"]), (1.5, p["use"])] for p in e.book.parts if p["names"]}, 4)
    tokens = rank(query, {n: [(3, n), (1.5, f"{t.get('usage', '')} {t.get('group', '')}")] for n, t in e.book.tokens.items()}, 4) if not drawn else []
    places = {}
    for name, node in e.settings.nodes.items():
        spoken = (node.get("vocabulary") or {}).get("en") or {}
        places[name] = [(3, e.settings.title(node)), (1.5, " ".join([*spoken.get("words", []), *spoken.get("phrases", []), (node.get("description") or {}).get("en") or ""]))]
    settings = rank(query, places, 5)
    by_id = {p["id"]: p for p in e.atlas.pictures}
    if pictures:
        out.append("SCREENS WITH A PICTURE")
        out += [f"  {i}: {by_id[i]['title']}. View {by_id[i].get('view', 'none')}" for i in pictures]
    if settings:
        out.append("PLACES IN SETTINGS")
        out += [f"  {i}: {e.settings.path(e.settings.nodes[i])}" for i in settings]
    if views:
        out.append("SWIFT VIEWS")
        out += [f"  {n} ({e.code.views[n]['file']}:{e.code.views[n]['line']}) {clip(e.code.views[n]['note'], 110)}".rstrip() for n in views]
    if pieces:
        out.append("PIECES OF A VIEW")
        out += [f"  {p['name']} of {p['view']} ({p['file']}:{p['line']}) {clip(p['note'], 110)}".rstrip() for p in (e.code.pieces[int(i)] for i in pieces)]
    if parts:
        out.append("APPROVED PARTS")
        out += [f"  {n}: {clip(e.book.part_of[n]['use'], 170)}" for n in parts]
    if tokens:
        out.append("TOKENS")
        out += ["  " + token_line(n, e.book.tokens[n]) for n in tokens]
    rules = rule_lines(e, query)
    if rules:
        out += ["RULES IN DESIGN.md", *rules]
    chosen = decisions_for([], query, 4)
    if chosen and out:
        out.append("FOUNDER DECISIONS")
        out += [f"  - {line}" for line in chosen]
    if out:
        out.append("NEXT: run this command again with one exact name from above to get its full card.")
    return out


def section_lines(e: Everything, title: str) -> list[str]:
    return [f"DESIGN.md:{e.book.heading[title]} {title}", *(f"  {number}: {line}" for number, at, line in e.book.lines if at == title)]


def rule_lines(e: Everything, query: list[str]) -> list[str]:
    """The rules that fit best. A short section named by the query is printed whole, so no rule is left out."""
    whole = [t for t in e.book.heading if t not in ("Approved parts", "Values") and set(query) & set(words(t)) and len(e.book.sections[t]) < 2500]
    out = [line for title in whole[:2] for line in section_lines(e, title)]
    texts = {str(n): [(3.0, line), (1.5, title)] for n, title, line in e.book.lines if title not in ("Approved parts", *whole) and len(line) > 20}
    at = {str(n): (title, line) for n, title, line in e.book.lines}
    # A rule that shares only one word of a longer query is noise.
    near = [n for n in rank(query, texts, 8) if 2 * len(set(query) & set(words(" ".join(at[n])))) > len(set(query))]
    return out + [f"  DESIGN.md:{n} [{at[n][0]}] {clip(at[n][1], 420)}" for n in near[: 2 if whole else 4]]


def lookup(e: Everything, phrase: str) -> list[str]:
    name = phrase.strip().strip("`")
    if name.endswith(".swift"):
        paths = [p for p in e.code.text if p == name or p.endswith("/" + name.split("/Sources/")[-1].lstrip("/")) or os.path.basename(p) == os.path.basename(name)]
        views = [v for p in paths for v in e.code.by_file.get(p, [])]
        out = []
        for path in paths:
            out += file_lines(e, path)
        return out + (view_card(e, views[0]["name"]) if len(views) == 1 else [])
    heading = next((t for t in e.book.heading if t.lower() == name.lower() and t not in ("Approved parts", "Values")), None)
    if heading:
        return [*section_lines(e, heading), "NEXT: this is only the DESIGN.md section. Add one more word to search the screens, parts and tokens too."]
    bare = re.sub(r"[({].*$", "", name).lstrip(".")
    folded = {n.lower(): n for n in e.code.views}
    pictures = {p["id"].lower(): p for p in e.atlas.pictures}
    tokens = {**{n.lower(): n for n in e.book.tokens}, **{n.split(".")[-1].lower(): n for n in e.book.tokens}}
    settings = {i.lower(): n for i, n in e.settings.nodes.items()}
    key = bare.lower()
    if key in pictures:
        shot = pictures[key]
        out = picture_lines(e, shot, 6000)
        if shot.get("view") in e.code.views:
            card = view_card(e, shot["view"])
            cut = next((i for i, line in enumerate(card) if line.startswith("PICTURE")), len(card))
            after = next((i for i in range(cut, len(card)) if card[i].startswith(("TESTS", "FOUNDER"))), len(card))
            out += card[:cut] + card[after:]
        return out
    if key in folded and folded[key] not in e.book.part_of:
        return view_card(e, folded[key])
    part = next((n for n in e.book.part_of if n.lower() == key), None)
    if part:
        return part_card(e, part)
    if key in tokens:
        token = e.book.tokens[tokens[key]]
        uses = [u for u in run("git", "grep", "-lwF", tokens[key].split(".")[-1], "--", APP).split("\n") if u and "generated" not in u]
        out = ["TOKEN " + token_line(tokens[key], token),
               f"  VALUE: DESIGN.md:{e.book.token_line.get(tokens[key], 0)}  SWIFT: {e.code.declaration(tokens[key].split('.')[-1])}"]
        if token.get("note"):
            out.append("  " + clip(token["note"], 700))
        out.append(f"  USED IN {len(uses)} file(s): " + ", ".join(os.path.basename(u) for u in uses[:8]))
        return out
    if key in settings:
        return setting_card(e, settings[key])
    return code_card(e, bare) or search(e, phrase)


def code_card(e: Everything, name: str) -> list[str]:
    """An exact name in the app's code that draws nothing itself, such as a view's helper or its numbers."""
    where = e.code.declaration(name) if re.search(r"[a-z0-9][A-Z]", name) else None  # one plain word is a search
    if not where:
        return []
    path, line = where.rsplit(":", 1)
    note = e.code._note(e.code.text[path].split("\n"), int(line) - 1)
    _, owner, _ = e.code.enclosing(path, int(line))
    out = [f"CODE {name}  {where}" + (f"  in {owner}" if owner and owner != name else "")]
    if note:
        out.append("  " + clip(note, 360))
    users = [v["name"] for v in e.code.views.values() if v["name"] != name and re.search(rf"\b{re.escape(name)}\b", uncommented(e.code.body(v)))]
    if users:
        out.append("USED BY: " + ", ".join(f"{u} ({place(e, u)})" for u in users[:10]) + (f" and {len(users) - 10} more" if len(users) > 10 else ""))
    return out


def front_page(e: Everything) -> list[str]:
    out = ["The macOS app's look, on one page. Run `scripts/design/ui.py <words or exact name>` for more.", "", "RULES (cut short from DESIGN.md; search for a rule's words to read all of it)"]
    section = None
    for title, lead in e.book.rules():
        if title != section:
            out.append(f"  {title}")
            section = title
        out.append(f"  - {clip(lead, 190)}")
    out += ["", "APPROVED PARTS (use these; exact name gives file, example and what never to use instead)"]
    out += [f"  {' / '.join(p['names'][:3]) or p['title']}: {clip(re.split(r'[.:;] ', p['use'])[0], 90)}" for p in e.book.parts]
    out += ["", "SCREENS WITH A PICTURE (id: Swift view)"]
    groups: dict[str, list[str]] = {}
    for picture in e.atlas.pictures:
        if picture["group"] in ("Settings pages", "Setup screens", "History screens", "Hand photos"):
            groups.setdefault(picture["group"], []).append(f"{picture['id']}: {picture.get('view', 'none')}")
        else:
            groups.setdefault(picture["group"], []).append(picture["id"])
    out += [f"  {group}: " + ", ".join(ids) for group, ids in groups.items()]
    return out


# ---------------------------------------------------------------- checks


def check(e: Everything) -> list[str]:
    problems = []
    for picture in e.atlas.pictures:
        view = picture.get("view")
        if not view:
            problems.append(f"atlas.json: {picture['id']} names no view")
        elif not drawer(e, view):
            problems.append(f"atlas.json: {picture['id']} names {view}, which is not in the code")
        if picture["id"] not in e.atlas.notes:
            problems.append(f"inventory.md: no section for {picture['id']}")
        problems += [f"missing picture file {f}" for f in e.atlas.files(picture) if not (REPO / f).exists()]
    for part in e.book.parts:
        if not part["names"]:
            problems.append(f"DESIGN.md: a part row names nothing: {clip(part['title'], 80)}")
        problems += [f"DESIGN.md: the part {n} is not in the code" for n in part["names"] if not e.code.declaration(n)]
    return problems


def self_test(e: Everything) -> list[str]:
    """Known answers from the real owners, and proof that a broken link is reported."""
    failures = []

    def expect(label: str, ok: bool) -> None:
        if not ok:
            failures.append(label)

    rows = [r for r in read(BOOK).split("\n## Approved parts")[1].split("\n## ")[0].split("\n") if r.startswith("| ") and not r.startswith(("| Part ", "|---"))]
    expect(f"every part row is read ({len(e.book.parts)} of {len(rows)})", len(e.book.parts) == len(rows))
    # The names come from the owners, so renaming a screen never breaks this test.
    part = next(n for n in e.book.part_of if n in e.code.views)
    token = next(n for n, t in e.book.tokens.items() if t["family"] == "colors")
    shot = next(p for p in e.atlas.pictures if p.get("view") in e.code.views and p["view"] not in e.book.part_of)
    setting = next(n for n in e.settings.nodes.values() if n["title"].get("en") and n["id"] not in e.code.views)
    heading = next(t for t in e.book.heading if t not in ("Approved parts", "Values"))
    cards = {part: "NEVER INSTEAD", token: "light #", shot["id"]: f"VIEW {shot['view']}", shot["view"]: shot["id"], heading: "DESIGN.md:",
             setting["id"]: setting["title"]["en"], e.code.views[shot["view"]]["file"]: f"view {shot['view']}"}
    for query, wanted in cards.items():
        expect(f"card {query} shows {wanted}", any(wanted in line for line in lookup(e, query)))
    expect("a search finds a picture by its title", any(shot["id"] in line for line in lookup(e, f"find {shot['title']}")))
    expect("nonsense finds nothing", lookup(e, "zzqxv") == [] and lookup(e, "zzqxvQxzzv") == [])
    page = Code.__new__(Code)
    page.text = {"Labels.swift": 'enum Labels {\n  static func save(\n    all: Bool\n  ) -> String {\n    all ? "Save every word" : "Save"\n  }\n}\n',
                 "Page.swift": '// Save every word: a comment, never the answer\nstruct Page: View {\n  var title: String { Labels.save(all: true) }\n'
                               '  /// The row.\n  private func row(\n    tight: Bool\n  ) -> some View {\n    let size = 3\n    return Text(title)\n  }\n}\n'}
    page.pieces = [piece for path, text in page.text.items() for piece in page._pieces(path, text)]
    expect("a page's piece is read", [(p["name"], p["line"], p["view"], p["note"]) for p in page.pieces] == [("row", 5, "Page", "The row.")])
    expect("on-screen words lead to the piece that draws them", page.drawn_words("save every word") == ["Page.swift:9 in row of Page, through title < save"])
    kinds = Code.__new__(Code)
    kinds.views = {}
    kinds._declare("Kinds.swift", [line for kind in ("View", "Layout", "Shape", "ShapeStyle", "ButtonStyle", "NSViewRepresentable", "Sendable")
                                   for line in (f"package struct A{kind}: {kind} {{", "}")])
    expect("everything that draws or arranges is a part of the look", list(kinds.views) == ["AView", "ALayout", "AShape", "AShapeStyle", "AButtonStyle", "ANSViewRepresentable"])
    piece = next(p for p in e.code.pieces if re.search("[a-z][A-Z]", p["name"]) and p["name"] not in e.code.views)
    expect(f"an exact name in the code is answered with its place ({piece['name']})", any(line.startswith(f"CODE {piece['name']}  ") for line in lookup(e, piece["name"])))
    kept, shot["view"] = shot.get("view"), "NoSuchViewAnywhere"
    expect("a renamed view fails the check", any("NoSuchViewAnywhere" in p for p in check(e)))
    expect("a renamed view is reported on the card", any("BROKEN LINK" in line for line in picture_lines(e, shot, 10)))
    shot["view"] = kept
    return failures


def main(arguments: list[str]) -> int:
    if arguments and arguments[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    try:
        everything = Everything()
        if arguments == ["--check"] or arguments == ["--self-test"]:
            problems = check(everything) if arguments == ["--check"] else self_test(everything)
            print("\n".join(problems) if problems else f"{arguments[0][2:]}: OK")
            return 1 if problems else 0
        lines = lookup(everything, " ".join(arguments)) if arguments else front_page(everything)
    except OwnerError as error:
        print(f"ui.py cannot answer: {error}", file=sys.stderr)
        return 2
    if not lines:
        print(f"Nothing found for {' '.join(arguments)!r} in DESIGN.md, the atlas, the Settings Map or {APP}. "
              "Try other words. This is not proof that it does not exist.")
        return 1
    print(f"[{REPO}]")
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
