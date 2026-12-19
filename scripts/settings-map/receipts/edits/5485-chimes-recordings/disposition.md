# Chimes and Recordings pages re-review (#5485)

Why: the Chimes page and the Recordings page were redesigned. Eight searchable places kept their id
and behaviour, but their English title or description changed: recordingChimes, recordingChime,
saveDictationRecordings, dictationRecordingRetention, meetingRecordingRetention,
recordingStorageWarningThreshold, recordingThresholdBehavior and deleteRecordings.

How: one isolated Codex session (2026-12-18) saw the old and new English of each place, what each
place does now, and every block in all 32 languages. Prompt `review-prompt.txt`, answer
`review-all.txt`.

Result: no word or phrase became untrue because of the redesign.

Adopted: German only, one word on two places. The old German descriptions of recordingChimes and
recordingChime carried the word "Signalton". The new page shows no fixed description for the switch
and "Signaltöne" for the list, so the German search "den Signalton ausschalten" found nothing.
"Signalton" is now a German search word on both places. It is the app's own reviewed German word
for a chime (the earlier descriptions), so it did not go to the German council.

Not adopted:
- An extra everyday phrase for the new English names on deleteRecordings ("free up space") and
  recordingChime ("choose a sound") in each language. The interface languages find both places by
  their new titles; the other languages keep titles and phrases that still describe the place.
- Rewordings of the first recordingThresholdBehavior phrase in et, hu, ja, ko, lv, ro, sk and sl.
  The redesign did not cause them.
Both lists stay in `review-all.txt` for a later vocabulary pass.
