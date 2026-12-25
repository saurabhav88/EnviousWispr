---
title: "Live Transcription That Keeps Up With You"
description: "What changes when transcription happens while you speak."
topic: behind-enviouswispr
pubDate: 2026-07-04
updatedDate: 2026-12-25
tags: ["dictation", "macos", "live-transcription", "whisper", "on-device"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "live transcription mac"
  - "real time dictation macos"
  - "whisper streaming mac"
  - "on device live transcription"
  - "dictation without waiting"
faqs:
  - question: "Does live transcription send my audio to the cloud?"
    answer: "No. Transcription runs entirely on your Mac whether Faster Transcription is on or off. Audio never leaves your device in either mode; the timing difference is whether work happens while you speak or after you stop (note that on Parakeet Ultra, Faster Transcription also produced more word errors and lost endings in our tests)."
  - question: "Why does Faster Transcription turn off when Spoken language is on Automatic?"
    answer: "On Whisper, Faster Transcription has to commit to one language in the opening seconds of audio, which isn't enough to detect a language reliably. With Spoken language set to Automatic, the switch stays disabled and forced off, and Whisper waits until you stop. Pick a specific language under Dictation Settings > Engine to stream while you speak."
  - question: "Does it work with Parakeet Ultra, Cohere Large, and Cohere Small?"
    answer: "Yes on Parakeet Ultra (formerly called Fast; Macs awaiting the upgrade may show Parakeet v3), though we recommend leaving it off there: it raised word errors from 2.0% to 3.7% in our tests and saves no noticeable time under a minute. Cohere Large and Cohere Small always transcribe after you stop."
  - question: "Is transcribing while I speak less accurate?"
    answer: "On Whisper with a specific language chosen, transcribing while you speak is close in accuracy to waiting until you stop, though it can occasionally drop a final word or two. On Parakeet Ultra, joining overlapping chunks introduces more errors."
---

*Note: This feature launched in July 2026 under the name "Live transcription" and is now called **Faster Transcription** in EnviousWispr 2.6.4.*

Finish a five-minute dictation and wait while your Mac processes the recording, and that quiet gap pulls you right out of your train of thought. On long notes, especially when you talk through a whole idea in [an hour-long session](/blog/you-can-now-dictate-for-a-full-hour/), waiting after you stop is the part you feel.

EnviousWispr is a free, on-device dictation app for Apple Silicon Macs. When you turn on [Faster Transcription](/help/live-transcription-streaming-asr/) in **Dictation Settings** > **Engine**, a supported speech model transcribes while you speak instead of waiting until you release the key. (That covers transcription; AI polish with our own **EG-1** cleanup models, **EG-1**, **EG-1 Mini**, and **EG-1 Micro**, scoring **96.8%**, **95.6%**, and **92.4%** on our 1,462-case English [public cleanup benchmarks](/benchmarks/), or your chosen polish engine runs afterward and takes time that scales with length.)

One distinction up front: **Faster Transcription** changes when the speech engine does its work, while [Live Preview](/help/live-preview-words-on-screen/) is the separate setting that shows words on screen as you speak. Turning Faster Transcription on can pause the Universal Live Preview engine while you're talking.

## How Whisper streams while you speak

With **Whisper** and a specific **Spoken language** chosen, EnviousWispr checks incoming audio roughly every second and runs overlapping passes over what you've said so far. Completed segments get committed once two consecutive passes agree on them. If pass one hears "let's meet at the" and pass two hears the same words, the confirmed prefix moves forward once the segment settles. When passes disagree, those words stay tentative until more audio arrives, and completed segments are set aside so each new pass only works on the active tail of your recording.

This design adapts [whisper_streaming](https://github.com/ufal/whisper_streaming) from a research group at Charles University that studies live speech translation. When you stop speaking, most of your recording is already confirmed, leaving only the final unconfirmed words to finish.

If streaming hits an error or runs past an internal limit, EnviousWispr keeps your full audio on the side and falls back to transcribing it in one batch pass when you stop, so the fast path doesn't put your recording at risk.

## How Faster Transcription behaves across all four speech models

**Faster Transcription** is one shared switch under **Dictation Settings** > **Engine**, and it ships off by default. How it behaves depends on which local speech model you use:

| Speech model | Spoken language | What Faster Transcription does | Recommendation |
|---|---|---|---|
| **Whisper** | Specific language | Streams while you speak | Helpful if you often dictate over 1 minute |
| **Whisper** | **Automatic** | Switch disabled and forced off; transcribes after stop | Select a language first to stream |
| **Parakeet Ultra** | Any supported | Joins overlapping chunks while speaking | Leave off (more errors, no gain under 1 min) |
| **Cohere Large / Cohere Small** | Any supported | Unavailable; always transcribes after stop | Batch mode only |

On **Whisper** with **Spoken language** set to **Automatic**, EnviousWispr disables the Faster Transcription toggle (and keeps it off if you switch engines) because guessing a language from the opening couple of seconds gets it wrong too often, and confirmed words can't be taken back. Directly below the disabled switch it reads `"Select a language to use Faster Transcription."`, with the full explanation behind the **?** button beside it.

## Why we recommend leaving it off on Parakeet Ultra

On **Parakeet Ultra** (once called **Fast**; Macs awaiting the upgrade may show **Parakeet v3**), Faster Transcription splits audio into overlapping chunks and stitches the text back together. Those joins are where errors creep in.

In [our tests](/help/how-we-test-enviouswispr/) across 28 recordings and a replay of 500 real dictations comparing both settings on the same audio:

- Word errors rose from **2.0% to 3.7%**.
- Repeated or invented words jumped from **17 to 51**.
- About **1 dictation in 24** lost its final words.

On top of that, Parakeet Ultra is already fast enough on short notes that streaming saves no noticeable time under a minute, only pulling ahead around five minutes or longer. Leaving Faster Transcription off keeps Parakeet Ultra's higher accuracy intact.

Even on Whisper, short dictations under a minute feel much the same either way, and on very long recordings a single batch pass with full context can read slightly cleaner. Try it on Whisper when you regularly dictate past a minute with a fixed language.

## Your audio stays on your Mac

Whether Faster Transcription is on or off, your microphone audio stays on your Mac's chip, [offline with no upload and no account](/blog/macos-dictation-offline-private/), alongside earlier speed work like [moving Whisper onto the GPU](/blog/whisperkit-neural-engine-to-gpu/).

Update to EnviousWispr 2.6.4 or [download EnviousWispr free](/#download), and try **Faster Transcription** with **Whisper** on your next long voice note.
