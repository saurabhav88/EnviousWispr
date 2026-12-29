#!/usr/bin/env python3
"""Write the weights of the Core ML Silero v6.0 file that shipped until 2.6.5 as one flat file (#1780).

`SileroSpeechModel` reads the output: little-endian Float32 values, no header, in the order below.

The Core ML folder is in the git history. Usage (needs numpy):
  git archive 232391d36 Sources/EnviousWispr/Resources/VAD | tar -x -C <new empty folder>
  python3 make-silero-weights.py <folder>/.../silero-vad-unified-256ms-v6.0.0.mlmodelc out.bin
"""

import pathlib
import re
import struct
import sys

import numpy as np

BLOB = re.compile(
    r"tensor<(fp16|fp32), \[([\d, ]+)\]> (\w+) = const\(\)\[.*?offset = tensor<uint64, \[\]>\((\d+)\)"
)
HEAD_BIAS = re.compile(r"decoder_final_conv_bias_to_fp16 = const.*?val = tensor<fp16, \[1\]>\(\[(\S+?)\]\)")


def main():
    model, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    text, raw = (model / "model.mil").read_text(), (model / "weights/weight.bin").read_bytes()
    tensors = {}
    for kind, shape, name, offset in BLOB.findall(text):
        magic, _, size, start = struct.unpack_from("<IIQQ", raw, int(offset))
        if magic != 0xDEADBEEF:
            sys.exit(f"{name}: not a weight blob")
        dtype = np.float16 if kind == "fp16" else np.float32
        values = np.frombuffer(raw[start : start + size], dtype).astype("<f4")
        tensors[name] = values.reshape([int(part) for part in shape.split(",")])

    def gates(values):
        """Core ML rows: input, forget, output, new value. Ours: input, forget, new value, output."""
        first, second, third, fourth = np.split(values, 4)
        return np.concatenate([first, second, fourth, third])

    parts = [tensors["stft_forward_basis_to_fp16"]]
    for layer in (0, 2, 4, 6):
        parts += [tensors[f"encoder_layers_{layer}_{kind}_to_fp16"] for kind in ("weight", "bias")]
    # concat_1 is input to hidden, concat_2 hidden to hidden, concat_0 the bias.
    parts += [gates(tensors[name]) for name in ("concat_1", "concat_2", "concat_0")]
    parts += [tensors["decoder_final_conv_weight_to_fp16"]]
    parts += [np.array([float.fromhex(HEAD_BIAS.search(text).group(1))], "<f4")]
    flat = np.concatenate([part.reshape(-1) for part in parts]).astype("<f4")
    out.write_bytes(flat.tobytes())
    print(f"{flat.size} values, {out.stat().st_size} bytes")


if __name__ == "__main__":
    main()
