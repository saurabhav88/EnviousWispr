# German council digest: toggleMeetingKeybind (#5746)

Session: `ew-5746-vocab-de-2026-12-30` (run `run-1798629484-6bf603e1`, GPT on Azure `$0.001506` + Gemini on Antigravity quota `$0.00`).

Both reviewers flagged the trailing question mark and keeping the wording scoped to meetings rather than dictation:
1. Removed the trailing question mark from the second phrase and rewrote it to cover both starting and stopping from another app.
2. Added `"Meeting-Shortcut"` (Gemini suggestion) alongside `"Meetingaufnahme"`, `"Besprechung aufzeichnen"`, and `"EnviousMeet"` (4 words total, within 0 to 6).
3. Collision fix after `SettingsSearchBothLegsTests` (`de: kürzel`): replaced `"EnviousMeet-Tastenkürzel"` with `"EnviousMeet"` and dropped the repeated `"per Tastenkürzel"` from the second phrase so `toggleMeetingKeybind` does not crowd `recordKeybind` out of the top 5 for the query `"kürzel"`.

Adopted `de` block:
```json
{"words": ["Meetingaufnahme", "Besprechung aufzeichnen", "EnviousMeet", "Meeting-Shortcut"], "phrases": ["globales Tastenkürzel zum Starten und Stoppen der Meetingaufnahme", "starte oder stoppe die Meetingaufnahme aus einer anderen App"]}
```
