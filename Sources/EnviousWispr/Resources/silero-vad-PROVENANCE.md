# Silero VAD provenance (#1780)

`VAD/silero-vad-v6.0.gguf` is the speech detector of dictation and meetings. It runs on
`CTranscribe` (`transcribe-cpp-PROVENANCE.md`), on the CPU.

| Field | Value |
|---|---|
| Weights | https://github.com/snakers4/silero-vad tag `v6.0`, `src/silero_vad/data/silero_vad_16k_op15.onnx` (sha256 `794ed8a51d4f37faf0555383aa34dbaeeb83e3031a1df1e0351c457e1142bd3e`) |
| File layout | https://huggingface.co/handy-computer/silero-vad-v6.2-gguf `silero-vad-v6.2-F32.gguf` (sha256 `0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6`). Upstream publishes no v6.0 GGUF. Every tensor is replaced, so only the metadata strings still say v6.2 |
| Converter | `scripts/vad/make-silero-gguf.py`. Control: the v6.2 weights give the published v6.2 file exactly |
| Output | `silero-vad-v6.0.gguf`, 1,241,056 bytes, sha256 `cc15cc852773ec661320a11de2d5f3f5a71f5f3259c9c37aa9f00efacfe9e2f9` |
| Expected values | `Tests/Fixtures/vad-silero/official-v6.0-frames.json`, from the official `silero_vad.onnx` v6.0 (sha256 `597d30b3ec076608d059477bb14cfeffdf951bf5cae370d38f65d33bbfe82004`) |
| Licence | MIT, Silero Team: `silero-vad-LICENSE.txt` beside this file |

The Core ML conversion by FluidInference that shipped before was the same v6.0 model. It was
removed because the app crashed inside Core ML on early macOS 14 (#1780).
