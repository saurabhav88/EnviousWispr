# Capsule card line re-review (#5354 part 3)

Why: the Capsule card's English description changed from "A compact pill with a dot and level
meter." to "A compact pill with the rainbow mark and a timer." (the Tune-up Capsule pill shows the
rainbow lips mark, a timer and, hands-free, a lock; no dot, no level meter). Every language's
`pillStyle.capsule` block named the dot or the meter, so every block was rewritten.

How: `review-driver.py.txt` started one fresh isolated Codex session per language (32 languages,
English included; 2026-12-13). Each session saw the old block, the new and old English, what the
Capsule now shows, and the sibling blocks (Style, Level Rail, Reading Well, Configure Live Preview,
the Recording Pill tab, Position). It was told to drop every dot and meter word, add the rainbow
mark (logo, lips) and the timer, and tie the timer to the compact pill, because Level Rail and
Reading Well also show a timer. Prompts are `prompt-<lang>.txt`; answers are `review-<lang>.txt`.
All 32 exited 0 and returned valid JSON.

Mechanical check of all 32 answers: one id, the block's own language, no title for en, de, fr and
es, the other languages' titles unchanged, 0 to 6 words, 1 to 3 phrases, no dashes.

Adopted: 27 languages exactly as returned. Croatian and Slovenian as returned plus one restored
word each: "kompaktni pokazivač" (hr) and "kompaktni kazalnik" (sl), "compact indicator", still true
of the Capsule, which their sessions had dropped (Codex whole-diff review round 1, P2: the hr word
found Capsule on main; sl is the same case). Every other dropped word names the dot or the meter, or
still matches through the card's title.

German, French and Spanish: the GPT + Gemini council (session
`ew-5354-capsule-line-l10n-2026-12-13`, `council-digest.md`) checked the three Codex blocks
against the app's own words in those languages. Adopted a merge of both answers:
- French and Spanish use the app's timer words ("minuteur", "temporizador") in place of "chrono"
  and "cronómetro", and the app's pill and mark words ("pastille", "symbole arc-en-ciel";
  "píldora", "distintivo del arcoíris"). French "arc-en-ciel" keeps its hyphens.
- German uses the card's own "Kapsel" and "Regenbogensymbol" in the first phrase.
- Each language keeps a lips word, the Capsule's own mark, which Level Rail does not show.
- Kept as aliases: French "petite capsule" (French card title "Capsule"), Spanish "cápsula" (the
  old Spanish title alias in the previous block).
