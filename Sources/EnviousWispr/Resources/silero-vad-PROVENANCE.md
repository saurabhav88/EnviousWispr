# Silero VAD provenance (#1780)

`VAD/silero-vad-v6.0.bin` holds the weights of the speech detector of dictation and meetings.
`SileroSpeechModel` (`EnviousWisprAudio`) runs it with Accelerate on the CPU.

| Field | Value |
|---|---|
| Model | Silero VAD `v6.0`, 16 kHz, https://github.com/snakers4/silero-vad |
| Source file | FluidInference's Core ML conversion, `silero-vad-unified-256ms-v6.0.0.mlmodelc` (https://huggingface.co/FluidInference/silero-vad-coreml), as shipped in this repo until revision `232391d36` |
| Converter | `scripts/vad/make-silero-weights.py` |
| Output | `silero-vad-v6.0.bin`, 309,121 Float32 values, 1,236,484 bytes, sha256 `9b085cb6515bee81c9637d6e38fbbcf09ecec196ad57eadb47b621b362f62adc` |
| Expected values | `Tests/Fixtures/vad-silero/shipped-coreml-scores.json`, written by `scripts/vad/make-shipped-scores.swift` from the same Core ML file |
| Licence | MIT, Silero Team: `silero-vad-LICENSE.txt` beside this file |

The Core ML file was removed because the app crashed inside Core ML on early macOS 14 (#1780).
