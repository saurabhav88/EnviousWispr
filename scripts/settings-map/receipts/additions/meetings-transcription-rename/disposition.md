
## Auto-detect phrases moved to meetingTranscriptLanguage (Codex review round 10)

The retired `meetingTranscriptAutoDetect` switch became the Auto row of the Transcript language window. Its reviewed words and phrases (all 32 languages, Phase-0-era review in `additions/meetingTranscriptAutoDetect.json` on main) were moved verbatim onto `meetingTranscriptLanguage`, deduplicated, so a query such as "turn off automatic language detection for meeting transcripts" still reaches the control that now does it (choose a language instead of Auto). Wording is unchanged, so the earlier per-language naturalness review stands; the accuracy target is the Transcript language row, whose window offers Auto and every lockable language.
