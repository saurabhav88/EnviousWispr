# Silero v6.0 expected values (#1780)

- `official-v6.0-frames.json`: the official ONNX model's speech probability for each 512-sample frame of three synthetic fixtures in this repo. Written by `scripts/vad/make-silero-expected.py` from `silero_vad.onnx` v6.0 (hash in `Sources/EnviousWispr/Resources/silero-vad-PROVENANCE.md`).
- `fluidaudio-boundaries.json`: 24 random probability sequences (one value per 4,096 samples) and the start and end events that FluidAudio's own `streamingStateMachine` gave for them, run from the pinned source (`8e64f574c772632c4ebfd037585e5d14c3910c68`) with threshold 0.5, padding 0 and the `minSilence` of each case. Each event is `[chunk index, kind, sample index]`. `SpeechBoundaryTracker` replaces that function and must give the same events.
