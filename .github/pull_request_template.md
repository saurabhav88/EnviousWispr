## Summary
<!-- What does this PR do and why? Link to a feature request if applicable (docs/feature-requests/). -->

## Changes
<!-- Bullet list of key changes. -->

-

## Known limits
<!-- Leftovers this PR does not fix: anything found in the PR's own area that was not small
     enough to fix here, review findings left for later, and unrelated findings. One line each:
     what it is, why it is not fixed here, and the later PR or plan step that owns it, if any.
     A new GitHub issue only as global GR-STAY-IN-SCOPE allows (founder 2026-12-04).
     Write "None" when there are none. -->

-

## Pre-Merge Checklist

### Phase 3 Evidence
- [ ] Record the Phase 3 evidence for this lane as `.claude/knowledge/phase3-validation.md` FACT: lane-obligations asks, and one sentence for each skipped step.

### Code Quality
- [ ] Commits follow conventional commit format (`type(scope): message`)
- [ ] No hardcoded API keys or secrets
- [ ] No `@preconcurrency import` removed from FluidAudio/WhisperKit/AVFoundation

### Polish Eval (if touches `Sources/EnviousWisprLLM/`, `CustomWordsManager.swift`, or `scripts/eval/`)
- [ ] Swift → Python sync done: if Swift polish logic changed (prompts, vocab defaults, analyzer thresholds), `scripts/eval/acceptance_gate.py` mirror updated in this same PR
- [ ] If this PR ships a new polish capability: new labeled cases added to `scripts/eval/corpus/ci_corpus.jsonl`
- [ ] If baseline is bumped: PR body includes `BASELINE-BUMP: <one-line reason>` + founder approved

### Release Housekeeping (if targeting a release)
- [ ] Version number updated in Info.plist (if applicable)
