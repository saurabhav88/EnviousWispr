---
title: "Faster Transcription"
description: "Whether to have text written while you are still speaking."
category: "speech-engines"
section: "Transcription"
order: 4
keywords: ["live transcription", "live", "live text", "real time", "realtime", "streaming", "as you talk", "write while i talk", "text appears while speaking", "faster transcription", "last words missing", "words repeated", "ending cut off"]
seeAlso: "live-transcription-that-keeps-up-with-you"
updated: 2026-12-25
deflection: "can_resolve"
---
Faster Transcription makes EnviousWispr turn your speech into text while you are still speaking, instead of all at once when you stop. The finished text is still pasted after you stop. It is off unless you turn it on. It was called Live transcription until recently.

**Leave it off on Parakeet Ultra. On Whisper, turn it on if you have picked a language and you often dictate for more than a minute. It is not available with Cohere Large or Cohere Small.**

### Turn Faster Transcription on or off

1. **Open EnviousWispr.** Click the EnviousWispr menu bar icon and select **Open EnviousWispr**.
2. **Go to Engine.** Click **Dictation Settings**, then **Engine**.
3. **Use the switch.** Switch **Faster Transcription** on or off. The question mark beside it explains what changes for the speech model you are on.

Nothing looks different in your document while you record. Only the timing of the work changes. It can pause the Universal Live Preview engine while you speak.

### Faster Transcription seems to do nothing

On Parakeet Ultra, it saves no time you would notice on a dictation under a minute. It only pulls ahead at around five minutes or longer.

On Whisper, selecting **Automatic** turns **Faster Transcription** off. Select a **Spoken language** in **Dictation Settings** > **Engine**, then turn **Faster Transcription** back on. Switching speech models does not turn it back on.

With Cohere Large or Cohere Small, the row says it is not available. Cohere models transcribe after you stop recording. To transcribe while you speak, use Parakeet Ultra, or Whisper with a language selected.

If you want to see words on screen while you speak, that is a different setting: see [Live Preview](/help/live-preview-words-on-screen/).

### Why I should leave it off on Parakeet Ultra

Parakeet Ultra transcribes overlapping pieces of your speech and joins them together. The joins are where mistakes appear, and the longer you talk, the more joins there are.

In our tests on the same audio (28 test recordings and a replay of 500 real dictations), word errors roughly doubled when Faster Transcription was on:

| Measure | Off | On |
| :--- | :--- | :--- |
| Word errors | 2.0% | 3.7% |
| Repeated or invented words | 17 | 51 |

About 1 dictation in 24 lost its final words when Faster Transcription was on, compared with the same recording transcribed after stopping.

### Why it works better on Whisper

Whisper keeps one continuous transcript instead of joining pieces together, so accuracy holds up better. It can still drop a final word now and then.

It has to know your language before it can start, because guessing the language from the first moment of audio gets it wrong too often. On Whisper, selecting **Automatic** turns **Faster Transcription** off. Select a **Spoken language**, then turn **Faster Transcription** back on. Switching speech models does not turn it back on.
