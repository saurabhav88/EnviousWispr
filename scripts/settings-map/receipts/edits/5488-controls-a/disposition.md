# Remove key… re-review (#5488, controls item 01)

Why: the AI Polish button that deletes a saved cloud API key was renamed from "Clear" to "Remove key…" and now asks for confirmation first. The place keeps its id (apiKey.clear) and its behaviour.

How: one isolated Codex session (2026-12-19) saw the old and new English, what the place does now, and every block in all 32 languages. Prompt `review-prompt.txt`, answer `review-answer.txt`.

Result: no word, phrase or title became untrue; every language already describes removing or deleting the saved key.

Adopted (old search terms kept findable):
- English word "clear key" (the old title was "Clear").
- German word "Schlüssel löschen" (the old German title was "Löschen").

Lead change after review: the reviewed proposal was "clear API key" and "API-Schlüssel löschen". With those words the plain searches "api key" and "api-schlüssel" ranked this remove button above the key fields (SettingsSearchMatchingTests, SettingsSearchBothLegsTests). The shorter words keep the old names findable without matching "API key" itself.
Spanish ("borrar clave API") and French ("effacer ma clé API enregistrée") already carry the old verbs.
