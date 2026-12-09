# Per-language rename review (#5282)

Why: the EnviousMeet "Models" tab became "Transcription" (`meetings.tab.models`), and its "Transcript engine" row became "Transcription model" with a new short line (`meetingTranscriptEngine`). Their search blocks still described the old names.

How: review-driver.py.txt started one fresh isolated Codex session per language (32 languages, English included; 2026-12-08). Each session saw only its language's current blocks for the two ids, the old and new names, what each place really is, and eight sibling blocks. Prompts are prompt-<lang>.txt; answers are review-<lang>.txt. All 32 exited 0 and returned valid JSON in the required shape (title only outside en, de, fr, es; 0 to 6 words; 1 to 3 phrases; no dashes).

Result: all 64 blocks adopted as returned, except German: "Livevorschau und Sprecherzuordnung" became "Live-Vorschau und Sprecherkennzeichnung" (the app's own German labels), and, after the GPT and Gemini council check (council-de-prompt.txt; session ew-5282-translations-2026-12-08), "Tab Transkription in EnviousMeet öffnen" became "Transkription in EnviousMeet". Gemini answered OK for both blocks.

After adoption: every word and phrase naming Parakeet or Whisper was removed from the `meetingTranscriptEngine` blocks (all languages). With them the row outranked the `meetingTranscriptEngine.parakeet` and `.whisper` choices for "meeting parakeet" and "meeting whisper" (`SettingsSearchMatchingTests` §18.1); each block keeps at least one phrase.
