---
title: "Live Transcription That Keeps Up With You"
description: "What changes when transcription happens while you speak."
topic: behind-enviouswispr
pubDate: 2026-07-04
updatedDate: 2026-12-20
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
    answer: "No. Live transcription runs entirely on your Mac, the same as regular transcription. The audio never leaves your device in either mode. The only difference is when the work happens: while you speak instead of after you stop."
  - question: "Why does live transcription turn off when Auto-detect language is on?"
    answer: "On Whisper, Faster Transcription has to commit to one language within the first couple of seconds of your recording, which is not enough audio to detect a language reliably. With Spoken language on Automatic, EnviousWispr waits until you stop and decides the language from more of your opening audio instead. Set a specific language on the Spoken language row under Dictation Settings > Engine so Whisper can transcribe while you speak."
  - question: "Does live transcription work with the Fast engine too?"
    answer: "Faster Transcription is available on Parakeet, including Parakeet Ultra, the model once called Fast, and on Whisper when Spoken language is set to a specific language. Cohere Large and Cohere Small transcribe after you stop. The setting is off by default, and we recommend leaving it off on Parakeet Ultra, where it raised word errors from 2.0% to 3.7% in our tests and saves no noticeable time under a minute."
  - question: "Is live transcription less accurate?"
    answer: "On Whisper, transcribing while you speak is about as accurate as waiting until you stop. It can still occasionally drop a final word or two."
---

*Update, December 20, 2026: as of version 2.6.4, the current model names are **Parakeet Ultra** and **Whisper**. A Mac still waiting for the Parakeet upgrade may show **Parakeet v3**. Faster Transcription is not available with the two new models, Cohere Large and Cohere Small. The rest of this post uses the names and settings from when it was written.*

The slowest part of dictation is not the talking. It is the moment after you stop, when you are waiting for your words to show up.

Until now, EnviousWispr's All Languages engine handled that moment the traditional way: it collected your audio while you spoke, and when you released the key, it transcribed the whole thing in one pass. That works, and it is accurate. But the wait grows with the length of the dictation. Talk for two minutes and you wait for two minutes of audio to be processed. Talk through a whole idea, the way [an hour-long session](/blog/you-can-now-dictate-for-a-full-hour/) invites you to, and the pause at the end starts to pull you out of your flow.

When **Faster Transcription** is switched on under **Dictation Settings** > **Engine** and a specific language is chosen, the All Languages engine transcribes while you speak. When you stop, most of the work is already done, shortening the wait after you release the key whether you spoke for ten seconds or ten minutes. (This is the transcription step; optional AI polish runs afterward and adds time that scales with length.)

## How it works

While you are talking, the engine quietly transcribes the audio it has so far, over and over, every couple of seconds. Each new pass hears a little more than the last one.

Here is the part I find genuinely elegant. A word is only committed once two consecutive passes agree on it. If the engine hears "let's meet at the" on one pass and the next pass hears the same thing, those words are locked in. If the passes disagree, the words stay tentative, and the engine waits for more audio to make up its mind. As full sentences get confirmed, they are set aside as finished, so each new pass only works on the recent, still-open part of your speech and stays fast across a long session.

This approach comes from a research group at Charles University that studies live speech translation, where the same problem shows up in a harder form. Their method, called [whisper_streaming](https://github.com/ufal/whisper_streaming), is the design we adapted. We benchmarked it against other candidates on real dictation before picking it; it won on both speed and text quality.

**A note on the name and default:** in the app this setting is called **Faster Transcription**, under **Dictation Settings** > **Engine**. It ships off by default. We recommend leaving it off on the Fast engine (where it raised word errors from 2.0% to 3.7% in [our tests](/help/how-we-test-enviouswispr/) and saves no noticeable time under a minute); it shines on All Languages with a locked language. The name changed because "live" was being read as "shows me my words as I speak", which is a different feature called Live Preview.

When Faster Transcription is streaming on All Languages with a locked language, nearly everything you said is already confirmed by the time you release the key. The engine finishes the last unconfirmed words, which can shorten the wait after stopping compared with transcribing the whole recording at the end.

And if anything goes wrong mid-recording, the engine keeps your full audio on the side and falls back to transcribing it in one pass, the traditional way. You always get your text. The fast path is never allowed to put your words at risk.

## What Auto-detect language changes

On the All Languages engine, one setting turns Faster Transcription off on purpose: Auto-detect language.

Streaming on All Languages has to commit to a language on its very first pass, in the opening couple of seconds of your recording. That is almost no audio to judge from. If it guessed wrong there, every confirmed word after that would be in the wrong language, and confirmed words cannot be taken back.

So with Auto-detect on, EnviousWispr does the careful thing on All Languages instead: it waits until you finish, then judges the language from more of your opening audio rather than the first couple of seconds. You get the normal end-of-recording wait, and in exchange you get far more reliable language detection, because guessing from the opening moment gets it wrong too often. The app notes this right under the toggle, so it is never a mystery.

If you dictate in one language, the fix is straightforward: pick it under **Dictation Settings** > **Engine**. Locked to a specific language, the All Languages engine streams while you speak.

Here is how **Faster Transcription** behaves on **All Languages**:

| Faster Transcription | Language setting | What All Languages does |
|---|---|---|
| On | A specific language | Transcribes while you speak, shortening the wait at stop |
| On | Auto-detect | Transcribes at the end for more reliable language detection |
| Off (default) | Either | Transcribes at the end |

On the **Fast** engine (Parakeet), Faster Transcription is separate and best left off: it joins overlapping chunks, saves no noticeable time under a minute, and only pulls ahead around five minutes or longer.

## When to leave it off

The toggle ships off by default for a reason. On the Fast engine, leaving it off keeps accuracy higher. And on All Languages with very long recordings, a single pass over the finished audio can produce slightly cleaner text, because the engine gets to hear everything with full context before writing anything down. If you regularly dictate long-form and care about every comma, try both and see which reads better for you. For everyday long dictation on the All Languages engine, turning it on gives you the transcription time back.

## Still on your Mac, in both modes

None of this changes where the work happens. Live or not, transcription runs entirely on your device, [with no upload, no server, and no account](/blog/macos-dictation-offline-private/). The audio from the microphone goes to the model running on your Mac's own chip and nowhere else. Live transcription changes when the work happens, not where.

If you have ever wondered why we care so much about squeezing speed out of local models, from [moving Whisper onto the GPU](/blog/whisperkit-neural-engine-to-gpu/) to this, it is because on-device only wins everyday adoption when you are not left waiting after you stop talking. This is one more piece of that.

Update to the latest version, or [download EnviousWispr free](/#download) if you have not tried it. Hold the key, talk for up to an hour per session, and see how much shorter the wait after stopping can be.
