# Silero v6.0 expected values (#1780)

- `shipped-coreml-scores.json`: the speech score for each 4,096 samples of three synthetic fixtures in this repo, from the Core ML file that shipped until 2.6.5. The key ends in `@<gain>`: each fixture runs at its own level and 100 times quieter. Written by `scripts/vad/make-shipped-scores.swift`.
- `fluidaudio-boundaries.json`: 24 random probability sequences (one value per 4,096 samples) and the start and end events that FluidAudio's own `streamingStateMachine` gave for them, run from the pinned source (`8e64f574c772632c4ebfd037585e5d14c3910c68`) with threshold 0.5, padding 0 and the `minSilence` of each case. Each event is `[chunk index, kind, sample index]`. `SpeechBoundaryTracker` replaces that function and must give the same events.
