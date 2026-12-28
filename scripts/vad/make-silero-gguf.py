#!/usr/bin/env python3
"""Write the Silero VAD v6.0 weights into the GGUF layout that transcribe.cpp reads (#1780).

The official v6.0 release has no GGUF. The published v6.2 GGUF has the same layout, so this
copies that file and replaces every tensor with the v6.0 ONNX weights. The metadata strings of
the output therefore still say v6.2; the weights are v6.0.

Usage (needs gguf, onnx, numpy):
  python3 -I make-silero-gguf.py --layout silero-vad-v6.2-F32.gguf \
      --weights v6.0/silero_vad_16k_op15.onnx --out silero-vad-v6.0.gguf
  python3 -I make-silero-gguf.py --layout silero-vad-v6.2-F32.gguf \
      --weights v6.2/silero_vad_16k_op15.onnx --check   # control: prints 0 difference

Sources and hashes: Sources/EnviousWispr/Resources/silero-vad-PROVENANCE.md.
"""

import argparse
import shutil
import sys

import gguf
import numpy as np
import onnx
from onnx import numpy_helper

TENSORS = {
    "frontend.stft_basis": "stft.forward_basis_buffer",
    "lstm.weight_ih": "decoder.rnn.weight_ih",
    "lstm.weight_hh": "decoder.rnn.weight_hh",
    "lstm.bias_ih": "decoder.rnn.bias_ih",
    "lstm.bias_hh": "decoder.rnn.bias_hh",
    "head.weight": "decoder.decoder.2.weight",
    "head.bias": "decoder.decoder.2.bias",
}
for layer in range(4):
    for kind in ("weight", "bias"):
        TENSORS[f"enc.{layer}.conv.{kind}"] = f"encoder.{layer}.reparam_conv.{kind}"


def onnx_weights(path):
    graph = onnx.load(path).graph
    return {
        item.name.replace("_model.", "").replace("model.", ""): numpy_helper.to_array(item)
        for item in graph.initializer
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--layout", required=True)
    parser.add_argument("--weights", required=True)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--out")
    target.add_argument("--check", action="store_true")
    args = parser.parse_args()

    weights = onnx_weights(args.weights)
    if args.out:
        shutil.copyfile(args.layout, args.out)
    reader = gguf.GGUFReader(args.out or args.layout, "r+" if args.out else "r")
    names = {tensor.name for tensor in reader.tensors}
    if names != set(TENSORS):
        sys.exit(f"tensor names differ: {sorted(names ^ set(TENSORS))}")
    largest = 0.0
    for tensor in reader.tensors:
        new = weights[TENSORS[tensor.name]].astype(np.float32).reshape(-1)
        if new.size != tensor.data.size:
            sys.exit(f"{tensor.name}: {new.size} values, expected {tensor.data.size}")
        largest = max(largest, float(np.abs(tensor.data.reshape(-1) - new).max()))
        if args.out:
            tensor.data.reshape(-1)[:] = new
    if args.out:
        reader.data.flush()
    print(f"{len(names)} tensors; largest difference from the layout file: {largest:.6g}")


if __name__ == "__main__":
    main()
