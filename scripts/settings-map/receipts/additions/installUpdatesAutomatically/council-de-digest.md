# installUpdatesAutomatically German council digest (#5480)

Council session `ew-5480-vocab-de-2026-12-18` (`run-1797632875-c3c08b8c`, GPT `gpt-6-2-sol` and Gemini `gemini-4-neon`), raw answers in the council's encrypted history.

- Both providers replaced `automatische App-Updates` with the more natural `automatische Updates`, kept `Auto-Update` and `Hintergrundupdates`, and cut the overly verbose documentation-like sentences (`unbemerkt`, `wenn kein App-Fenster offen ist`) from `review-de.txt`.
- Gemini proposed `Aktualisierung`, `Leerlauf`, and `inaktiv` in `words`; GPT warned that bare `inaktiv` is too broad and should stay inside the phrase `Updates installieren, wenn der Mac inaktiv ist`. Checking `SettingsSearchVocabulary.json` confirmed `unloadPolishModel` and its 6 duration choices already own `Leerlauf`, so adding bare `Leerlauf` would collide with `unloadPolishModel`.
- Reconciled with `review-de.txt` and existing `SettingsSearchVocabulary.json` entries: kept `Auto-Update`, `Hintergrundupdates`, `automatische Updates`, and `automatische Aktualisierung` (avoids colliding with `updateAlertInMenuBar` and `unloadPolishModel`); phrases `App-Updates automatisch herunterladen und installieren`, `die App im Hintergrund aktualisieren`, and `Updates installieren, wenn der Mac inaktiv ist`.
- Zero dropped aliases check: `installUpdatesAutomatically` is a new added ID and makes zero edits to any retained `blocks.<id>` entry in `reviewed-edits.json`, so zero aliases are dropped from any existing setting across all 32 languages.
