#!/usr/bin/env python3
"""Builds the files of the dictionary model (#5673) and the answers its tests compare with.

  build.py pieces  <run>          pieces.unigram: the word pieces, from <run>/tokenizer.json
  build.py words   <words.tsv>    words.bin: how common a word is (`word<TAB>Zipf frequency`)
  build.py model   <run>          DictionaryJudge.mlpackage: 8-bit Core ML, from <run>
  build.py fixture <run> <words.tsv>   the reference answers for DictionaryJudgeParityTests

<run> is the training folder: config.json, model.safetensors, heads.pt, tokenizer.json. It is not in
this repository; the shipped one and its exam are in the evidence folder that issue #5673 names.
Python 3.11 with numpy, tokenizers, torch, safetensors and coremltools.

words.bin, little endian: u32 first[65537], then u32 key[n] and u8 step[n]. The SHA-256 of the lower
case word gives the bucket (first 2 bytes) and the key (next 4 bytes), both big endian. Keys are
sorted inside a bucket. A step is half a Zipf point. A word that is not in the table is rarer than 3.5.
"""
import hashlib
import importlib.util
import json
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
RESOURCES = ROOT / "Sources/EnviousWisprLLM/Resources"
DATA = RESOURCES / "DictionaryJudgeData"
PACKAGE = RESOURCES / "DictionaryJudge.mlpackage"
FIXTURE = ROOT / "Tests/Fixtures/dictionary-judge/parity.json"
# The app's cutoffs, `DictionaryJudge.swift`.
LEARN, LEARN_WEAK, MEANT = 3.3652, 5.5, 1.3311
sys.path.insert(0, str(HERE))
import reference  # noqa: E402


def pieces(run):
    spec = importlib.util.spec_from_file_location(
        "meaning_assets", ROOT / "scripts/settings-map/meaning-assets.py")
    assets = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(assets)
    data = assets.build_unigram(json.loads((run / "tokenizer.json").read_text()))
    (DATA / "pieces.unigram").write_bytes(data)
    print("pieces.unigram", len(data), "bytes")


def read_words(path):
    """Only words that `\\w+` can find in a text; the others are never looked up."""
    steps = {}
    for line in open(path, encoding="utf-8"):
        word, zipf = line.rstrip("\n").split("\t")
        if re.fullmatch(r"\w+", word):
            steps[word] = round(float(zipf) * 2)
    return steps


def words(path):
    import numpy as np
    steps = read_words(path)
    keys = np.array([int.from_bytes(hashlib.sha256(w.encode()).digest()[:6], "big") for w in steps],
                    np.uint64)
    if len(np.unique(keys)) != len(keys):
        sys.exit("two words have the same key: use a longer key")
    order = np.argsort(keys)
    keys, values = keys[order], np.array(list(steps.values()), np.uint8)[order]
    counts = np.bincount((keys >> np.uint64(32)).astype(np.int64), minlength=1 << 16)
    data = (np.concatenate([[0], np.cumsum(counts)]).astype("<u4").tobytes()
            + (keys & np.uint64(0xFFFFFFFF)).astype("<u4").tobytes() + values.tobytes())
    (DATA / "words.bin").write_bytes(data)
    print("words.bin", len(keys), "words", len(data), "bytes")


def network(run):
    """The BERT body and both heads in plain steps, so the converter needs no model library."""
    import torch
    from safetensors.torch import load_file
    from torch.nn import functional as F
    config = json.loads((run / "config.json").read_text())
    hidden, heads = config["hidden_size"], config["num_attention_heads"]
    size, length, eps = hidden // heads, reference.LENGTH, config["layer_norm_eps"]
    clues = reference.LETTER_CLUES + reference.WORD_CLUES + reference.PIECE_CLUES

    class Judge(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.w = torch.nn.ParameterDict({
                k.replace(".", "_"): torch.nn.Parameter(v.float(), requires_grad=False)
                for k, v in load_file(run / "model.safetensors").items() if v.is_floating_point()})
            self.heads = torch.nn.ModuleDict({k: torch.nn.Sequential(
                torch.nn.Linear(hidden * 5 + clues, hidden), torch.nn.GELU(), torch.nn.Dropout(0),
                torch.nn.Linear(hidden, 1)) for k in "12"})
            self.heads.load_state_dict(
                torch.load(run / "heads.pt", weights_only=True, map_location="cpu"))

        def linear(self, name, x):
            return F.linear(x, self.w[name + "_weight"], self.w[name + "_bias"])

        def norm(self, name, x):
            return F.layer_norm(x, (hidden,), self.w[name + "_weight"], self.w[name + "_bias"], eps)

        def forward(self, ids, mask, place, name, num):
            hide = ((1.0 - mask) * -1e4)[:, None, None, :]
            x = self.norm(
                "embeddings_LayerNorm",
                F.embedding(ids, self.w["embeddings_word_embeddings_weight"])
                + self.w["embeddings_position_embeddings_weight"][None, :length]
                + self.w["embeddings_token_type_embeddings_weight"][None, :1])
            for i in range(config["num_hidden_layers"]):
                at = f"encoder_layer_{i}_"
                q, k, v = (self.linear(at + "attention_self_" + part, x)
                           .reshape(-1, length, heads, size).transpose(1, 2)
                           for part in ("query", "key", "value"))
                y = torch.softmax(q @ k.transpose(-1, -2) / size ** 0.5 + hide, -1) @ v
                y = y.transpose(1, 2).reshape(-1, length, hidden)
                x = self.norm(at + "attention_output_LayerNorm",
                              x + self.linear(at + "attention_output_dense", y))
                y = F.gelu(self.linear(at + "intermediate_dense", x))
                x = self.norm(at + "output_LayerNorm", x + self.linear(at + "output_dense", y))
            mean = lambda m: (x * m[..., None]).sum(1) / m.sum(1, keepdim=True).clamp(min=1.0)
            a, b = mean(place), mean(name)
            facts = torch.cat([x[:, 0], a, b, a * b, (a - b).abs(), num], -1)
            return torch.cat([self.heads["1"](facts), self.heads["2"](facts)], -1)

    return Judge().eval()


def features(question, padding):
    import numpy as np
    at, length = np.arange(reference.LENGTH), len(question["ids"])
    span = lambda a, b: ((at >= a) & (at < b)).astype(np.float32)[None]
    ids = np.full((1, reference.LENGTH), padding, np.int32)
    ids[0, :length] = question["ids"]
    return {"ids": ids, "mask": span(0, length), "place": span(*question["place"]),
            "name": span(*question["name"]), "num": np.array([question["num"]], np.float32)}


def model(run):
    import coremltools as ct
    import coremltools.optimize.coreml as optimize
    import numpy as np
    import torch
    reader = reference.Reader(run / "tokenizer.json", {})
    example = features(reader.read("Ask Clarenthal today.", 4, 14, "Klarenthal"), reader.padding)
    traced = torch.jit.trace(network(run), tuple(torch.tensor(x) for x in example.values()))
    converted = ct.convert(
        traced, outputs=[ct.TensorType("yes")], minimum_deployment_target=ct.target.macOS14,
        inputs=[ct.TensorType(k, x.shape, np.int32 if k == "ids" else np.float32)
                for k, x in example.items()],
        compute_precision=ct.precision.FLOAT16, compute_units=ct.ComputeUnit.CPU_ONLY)
    small = optimize.linear_quantize_weights(converted, optimize.OptimizationConfig(
        global_config=optimize.OpLinearQuantizerConfig(
            mode="linear_symmetric", weight_threshold=40000)))
    small.save(str(PACKAGE))


def fixture(run, table):
    import coremltools as ct
    import questions
    reader = reference.Reader(run / "tokenizer.json", read_words(table))
    judge = ct.models.MLModel(str(PACKAGE), compute_units=ct.ComputeUnit.CPU_ONLY)
    rows = []
    for sentence, start, end, word in questions.all_questions():
        question = reader.read(sentence, start, end, word)
        answer = [float(x) for x in judge.predict(features(question, reader.padding))["yes"][0]]
        # Another Mac or macOS may move a score a little: a question this near to a cutoff is left out.
        if min(abs(answer[0] - LEARN), abs(answer[0] - LEARN_WEAK), abs(answer[1] - MEANT)) < 0.1:
            continue
        rows.append({"sentence": sentence, "start": start, "end": end, "word": word, **question,
                     "yes": [round(x, 4) for x in answer]})
    FIXTURE.parent.mkdir(parents=True, exist_ok=True)
    FIXTURE.write_text(
        "[\n" + ",\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in rows)
        + "\n]\n")
    print(FIXTURE.name, len(rows), "questions")


if __name__ == "__main__":
    steps = {"pieces": pieces, "words": words, "model": model, "fixture": fixture}
    if len(sys.argv) < 3 or sys.argv[1] not in steps:
        sys.exit(__doc__)
    DATA.mkdir(parents=True, exist_ok=True)
    steps[sys.argv[1]](*map(pathlib.Path, sys.argv[2:]))
