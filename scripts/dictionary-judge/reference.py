"""How the dictionary model (#5673) reads one question. This is the training code's reader, and the
oracle for the app's own reader (`DictionaryJudgeInput.swift`, `DictionaryClues.swift`): `build.py
fixture` writes its output for `DictionaryJudgeParityTests`. The model learned on questions written
exactly this way, so a change here needs a new model.

One question: a sentence, the heard text at [start, end) in code points, and the dictionary word.
The pieces: <s> left << heard >> right </s> word </s> h_e_a_r_d </s> w_o_r_d </s>
"""
import difflib
import json
import re
import unicodedata

LENGTH = 96
LETTER_CLUES, WORD_CLUES, PIECE_CLUES = 18, 5, 6

CYRILLIC = dict(zip("абвгдеёзийклмнопрстуфхыэ", "abvgdeoziiklmnoprstufhie"))
CYRILLIC.update({
    "ж": "Z", "ц": "ts", "ч": "C", "ш": "S", "щ": "S", "ъ": "", "ь": "", "ю": "iu", "я": "ia",
    "і": "i", "ї": "i", "є": "e", "ґ": "g"})
GREEK = dict(zip("αβγδεζηθικλμνξοπρσςτυφχω", "avgdeziTiklmnxoprsstifho"))
FOLDED = {"ß": "ss", "ł": "l", "ø": "o", "æ": "e", "œ": "e", "đ": "d", "ð": "d", "þ": "t", "ı": "i"}
STARTS = [("kn", "n"), ("wr", "r"), ("ps", "s"), ("pt", "t")]
GROUPS = [
    ("tsch", "C"), ("sch", "S"), ("tch", "C"), ("eau", "o"), ("ough", "o"), ("igh", "ai"),
    ("sh", "S"), ("ch", "C"), ("cz", "C"), ("sz", "S"), ("rz", "Z"), ("ph", "f"), ("th", "t"),
    ("gh", "g"), ("ck", "k"), ("cq", "k"), ("qu", "kv"), ("wh", "v"), ("dg", "j"), ("gn", "n"),
    ("nj", "n"), ("lj", "l"), ("oo", "u"), ("ou", "u"), ("ee", "i"), ("ea", "i"), ("ie", "i"),
    ("ei", "ai"), ("ey", "ai"), ("ay", "ai"), ("eu", "oi"), ("aw", "o"), ("au", "o"), ("ow", "o")]
COARSE = str.maketrans({
    "b": "p", "d": "t", "g": "k", "v": "f", "z": "s", "S": "s", "Z": "s", "C": "s", "j": "s",
    "x": "s"})


def plain(text):
    """Lower case letters and digits without accents. Cyrillic and Greek become Latin letters."""
    out = []
    lower = unicodedata.normalize("NFC", text).lower().replace("й", "и")
    for ch in unicodedata.normalize("NFKD", lower):
        if unicodedata.category(ch) in ("Mn", "Cf"):
            continue
        known = CYRILLIC.get(ch, GREEK.get(ch, FOLDED.get(ch, ch)))
        out.append(known if ch.isalnum() else " ")
    return "".join(out)


def without_doubles(text):
    return re.sub(r"(.)\1+", r"\1", text)


def sound(text):
    words = []
    for word in plain(text).split():
        for start, short in STARTS:
            if word.startswith(start):
                word = short + word[2:]
        for group, short in GROUPS:
            word = word.replace(group, short)
        word = re.sub(r"c(?=[eiy])", "s", word)
        word = re.sub(r"g(?=[eiy])", "j", word)
        for old, new in (("c", "k"), ("q", "k"), ("x", "ks"), ("w", "v"), ("y", "i"), ("h", "")):
            word = word.replace(old, new)
        if len(word) > 3:
            word = re.sub(r"e$", "", word)
        words.append(without_doubles(word))
    return "".join(words)


def bones(text):
    """The consonants of the sound, with near ones made equal."""
    return without_doubles("".join(c for c in sound(text).translate(COARSE) if c not in "aeiou"))


def ratio(a, b):
    return difflib.SequenceMatcher(None, a, b, autojunk=False).ratio() if a or b else 1.0


def pairs(text):
    text = f"#{text}#"
    return {text[i:i + 2] for i in range(len(text) - 1)}


def letter_clues(sentence, start, end, word):
    heard, before = sentence[start:end], sentence[:start].rstrip()
    a, b = plain(heard).replace(" ", ""), plain(word).replace(" ", "")
    sound_a, sound_b, bones_a, bones_b = sound(heard), sound(word), bones(heard), bones(word)
    pairs_a, pairs_b = pairs(sound_a), pairs(sound_b)
    clues = [
        ratio(sound_a, sound_b), bones_a == bones_b, ratio(bones_a, bones_b), ratio(a, b),
        len(pairs_a & pairs_b) / max(1, len(pairs_a | pairs_b)),
        a[:1] == b[:1], bones_a[:1] == bones_b[:1],
        min(len(a), 20) / 20, min(len(b), 20) / 20,
        min(len(heard.split()), 4) / 4, min(len(word.split()), 4) / 4,
        a == b, heard[:1].isupper(), word[:1].isupper(),
        any(c.isupper() for c in word[1:]) or any(c.isdigit() for c in word),
        not before or before[-1:] in ".!?",
        bool(a and b) and (a.startswith(b) or b.startswith(a)), a[-1:] == b[-1:]]
    return [round(float(x), 3) for x in clues]


def word_clues(heard, word, steps):
    """`steps` maps a lower case word to twice its Zipf frequency (7 = 3.5, the lowest in the table)."""
    h, w = ([steps.get(x, 0) for x in re.findall(r"\w+", t.lower())] or [0] for t in (heard, word))
    return [x / 16 for x in (min(h), max(h), min(w), max(w))] + [float(min(h) >= 7)]


def piece_clues(heard_ids, word_ids, scores):
    out = []
    for ids in (heard_ids, word_ids):
        found = [scores[i] for i in ids] or [-20.0]
        out += [max(sum(found), -60.0) / -60, max(min(found), -20.0) / -20, min(len(found), 8) / 8]
    return [round(x, 4) for x in out]


class Reader:
    def __init__(self, tokenizer_path, steps):
        from tokenizers import Tokenizer
        self.tokenizer = Tokenizer.from_file(str(tokenizer_path))
        self.tokenizer.no_truncation()
        self.tokenizer.no_padding()
        self.steps = steps
        self.scores = [s for _, s in json.loads(self.tokenizer.to_str())["model"]["vocab"]]
        self.begin, self.padding, self.end = (
            self.tokenizer.token_to_id(t) for t in ("<s>", "<pad>", "</s>"))
        self.opening, self.closing = self.pieces(" <<"), self.pieces(">> ")

    def pieces(self, text):
        return self.tokenizer.encode(text, add_special_tokens=False).ids

    def read(self, sentence, start, end, word):
        spelled = lambda t: self.pieces(" ".join(t.replace(" ", "_")[:24]))
        heard_text = sentence[start:end]
        left = self.pieces(sentence[:start].rstrip()[-600:])
        right = self.pieces(sentence[end:].lstrip()[:600])
        heard, name = self.pieces(heard_text)[:24], self.pieces(word)[:24]
        letters = spelled(heard_text) + [self.end] + spelled(word) + [self.end]
        room = (LENGTH - 3 - len(self.opening) - len(self.closing) - len(heard) - len(name)
                - len(letters))
        if room < 0:
            letters, room = letters[:max(0, len(letters) + room)], 0
        if len(left) + len(right) > room:
            kept = min(len(left), max(room // 2, room - len(right)))
            left, right = left[len(left) - kept:], right[:room - kept]
        ids = [self.begin] + left + self.opening
        place = [len(ids), len(ids) + len(heard)]
        ids += heard + self.closing + right + [self.end]
        at = [len(ids), len(ids) + len(name)]
        ids += name + [self.end] + letters
        num = (letter_clues(sentence, start, end, word) + word_clues(heard_text, word, self.steps)
               + piece_clues(self.pieces(heard_text.lower()), self.pieces(word.lower()), self.scores))
        return {"ids": ids[:LENGTH], "place": place, "name": at, "num": num}
