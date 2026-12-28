#!/usr/bin/env python3
"""Store the official Silero v6.0 ONNX output for the repo's synthetic fixtures (#1780).

The output is the expected value for `TranscribeCppSpeechModelTests`: one probability for each
512-sample frame of raw 16 kHz audio, whole 4,096-sample chunks only.

Usage (needs onnxruntime, numpy): python3 make-silero-expected.py silero_vad.onnx <repo root>
"""

import json
import pathlib
import sys
import wave

import numpy as np
import onnxruntime

FIXTURES = [
    "Tests/Fixtures/vad-conditioning/fixture-noisy-cabin.wav",
    "Tests/Fixtures/vad-conditioning/fixture-noisy-mild.wav",
    "Tests/Fixtures/speaker-diarization/two-voice-30s.wav",
]


def main():
    model, root = sys.argv[1], pathlib.Path(sys.argv[2])
    session = onnxruntime.InferenceSession(model, providers=["CPUExecutionProvider"])
    result = {}
    for name in FIXTURES:
        with wave.open(str(root / name)) as source:
            assert (source.getnchannels(), source.getframerate(), source.getsampwidth()) == (1, 16000, 2)
            pcm = np.frombuffer(source.readframes(source.getnframes()), np.int16)
        audio = pcm.astype(np.float32) / 32768.0
        audio = audio[: len(audio) // 4096 * 4096]
        state, context, frames = np.zeros((2, 1, 128), np.float32), np.zeros(64, np.float32), []
        for start in range(0, len(audio), 512):
            frame = audio[start : start + 512]
            out, state = session.run(
                None,
                {"input": np.concatenate([context, frame])[None], "state": state,
                 "sr": np.array(16000, np.int64)},
            )
            context = frame[-64:]
            frames.append(round(float(out[0, 0]), 6))
        result[name] = frames
    target = root / "Tests/Fixtures/vad-silero/official-v6.0-frames.json"
    target.write_text(json.dumps(result, separators=(",", ":")) + "\n")
    print({name: len(frames) for name, frames in result.items()})


if __name__ == "__main__":
    main()
