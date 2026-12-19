# #5488 renames: search vocabulary disposition

One Codex session (repository read access) reviewed the ten changed Settings search entries in all 32 languages (prompt `review-prompt.txt`, answer `review-answer.txt`).

Adopted all 30 changes it proposed:
- `lockedLanguage` (Language to Spoken language): new translated title in the 28 non-interface languages.
- `selfLearningDictionary.forgetMemory` (Forget to Reset learning memory): new title in bg and sl; sl keeps the old title as a word. Applied to `additions/selfLearningDictionary.forgetMemory.json` (an added id) and its hash.

Kept unchanged, as the review found them still accurate: `fillerRemoval`, `spokenEmoji`, `appLanguage`, `snippets`, `polishModel.refresh`. Old names stay findable as words where they already were.

`cancelKeybind`, `pasteLastKeybind` and `copyLastKeybind` were in the review because the prompt proposed removing their short lines. The change kept those lines (every row keeps its grey line except Enable Dictionary, founder 2026-12-07), so their English and blocks are unchanged.
