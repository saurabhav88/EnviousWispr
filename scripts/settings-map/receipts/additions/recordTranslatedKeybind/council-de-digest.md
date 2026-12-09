# German council review, recordTranslatedKeybind (#5005), 2026-12-09

Council session `ew-5005-record-translate-vocab-de-2026-12-09`: GPT `gpt-6-2-sol` (Azure) and Gemini `gemini-4-hydrogen`, reasoning medium, no web tools. Prompt: `council-de-prompt.txt`. Raw answers stay in the council's encrypted history (run `run-1796793752-ad4b726b`); this file is the digest. Cost about $0.01 in total (GPT $0.0016, Gemini $0.0076).

Input: the German block from the per-language Codex review (`review-de.txt`).

- Gemini: block unchanged.
- GPT: replace "Ausgabesprache" with "Übersetzungssprache"; replace the phrase "wähle die Ausgabesprache für übersetzte Diktate" with "wähle die Zielsprache für dieses Tastenkürzel", because the language choice applies only to this shortcut.

Adopted: GPT's phrase, and "Übersetzungssprache" added as a word. Kept: "Ausgabesprache", because it is the reviewed term of the removed AI Polish output-language picker that German users searched for (carry-forward required by the #5005 plan), and Gemini kept it.
