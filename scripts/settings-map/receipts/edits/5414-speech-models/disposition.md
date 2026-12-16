# Speech model places (#5414)

The Engine tab became one speech model list. Three ids are new, six kept ids were reviewed again, twelve left the map.
`review-driver.py.txt` ran one fresh isolated Codex session per language (32) over nine places together, so each session could
separate the neighbours. Prompts `prompt-<lang>.txt`, answers `review-<lang>.txt`. Mechanical check of every answer: ids, language,
title rule, 0 to 6 words, 1 to 3 phrases, no dashes, exact product names. All adopted as returned; German with the council's points
(`council-de-digest.md`). The retired autoDetectLanguage searches moved to lockedLanguage. For transcriptionEngine.allLanguages the lead put back
the already reviewed words naming Turbo, GPU and WhisperKit, still true of the Whisper row (without them "whisperkit" found nothing).
