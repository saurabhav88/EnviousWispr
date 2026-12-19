---
title: "How Offline Dictation Works on Mac and What Stays On Device"
description: "What runs offline on Mac dictation, what still needs an internet connection, and how EnviousWispr handles speech, polish, and hands-free input."
topic: privacy-offline
pubDate: 2026-03-11
updatedDate: 2026-12-19
tags: ["privacy", "dictation", "offline", "macos", "accessibility"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "offline dictation mac"
  - "macos dictation offline"
  - "private speech to text mac"
  - "on-device dictation mac"
  - "hands free dictation mac"
faqs:
  - question: "Does macOS have a built-in offline dictation option?"
    answer: "Yes. Apple Dictation runs on-device on supported Apple Silicon Macs for short typing, though it lacks custom dictionaries, voice snippets, and one-hour hands-free recording. EnviousWispr always transcribes locally and can keep cleanup and AI polish on your Mac too."
  - question: "Can EnviousWispr really work without an internet connection?"
    answer: "Yes, once your chosen models finish downloading. Fast, All Languages, deterministic cleanup, EG-1, supported Apple Intelligence (macOS 26+), S1-mini, and downloaded Ollama models all work offline. OpenAI, Gemini, Claude, and Ollama hosted models require internet."
  - question: "What happens if I dictate offline while a cloud polisher is selected?"
    answer: "EnviousWispr still captures audio and transcribes locally on your Mac. When cloud polish cannot reach the provider, it falls back to the locally cleaned text from immediately before AI polish so you never lose your words."
  - question: "Is there a free offline dictation app for Mac?"
    answer: "Yes. EnviousWispr is free and open source under GPLv3, with no account, usage cap, or subscription. It requires an Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or later. A separate free Android app is also available."
---

When Wi-Fi drops on a flight or you are dictating confidential notes, voice input should not stop working or upload your voice to a third-party server.

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs (M1 or later, macOS 14 Sonoma or later; no Intel support), with a separate free [Android app](/android/). Transcription always runs locally on your Mac, and you can keep the entire workflow offline once models are downloaded.

## What runs offline vs what needs internet

Because EnviousWispr separates speech recognition from optional AI rewriting, each feature falls clearly on one side:

| Feature | Offline? | Details |
|---|---|---|
| **Speech engines (Fast & All Languages)** | Yes | Run locally on your Mac once downloaded. Audio never leaves your device. |
| **Cleanup, Dictionary & Snippets** | Yes | Filler removal, number/date formatting, custom words, **Self-Learning Dictionary**, and **Snippets** run locally. |
| **EG-1, S1-mini, Apple Intelligence** | Yes | EG-1 and S1-mini download once (macOS 14+); Apple Intelligence is built into macOS 26+. |
| **Ollama (downloaded models)** | Yes | Models pulled to your Mac run locally without internet after download. |
| **Ollama (hosted models)** | No | Listed under **Runs on Ollama's servers**; sends transcript text to Ollama and requires sign-in. |
| **OpenAI, Gemini, Claude polish** | No | Sends transcript text directly to that provider under your own API key. |
| **Record and translate** | No | Translates into 100 languages via an eligible cloud AI Polish model; greyed out with local polish. |
| **Transcribe a File & EnviousMeet (Mac)** | Yes (local) | Transcription, speaker labels, and **EG-M** summaries (16 GB+ memory) run locally; cloud summaries need internet. |

Initial downloads and update checks also require internet. Anonymous usage and crash reports can be turned off under **App Settings** > **Privacy**.

## How offline dictation works day to day

1. **Record.** Hold your recording keybind (Right Option by default) or double-press (or press **Space** while holding a standalone modifier key) to lock hands-free recording for up to an hour. While the microphone stays awake from a recent dictation, a half-second pre-roll buffer captures the start of your speech. An encrypted local backup protects the recording until text saves, when deletion is requested.
2. **Transcribe.** **Fast** (Parakeet Ultra, 25 European languages) runs sub-second transcription on Apple Silicon; **All Languages** (Whisper Large v3 Turbo, 99+ languages) runs on GPU.
3. **Clean up and polish.** Filler removal, dates/numbers, and custom spellings apply locally first. **EG-1** (in [three sizes](/blog/meet-the-new-eg-1-three-sizes/)), **Apple Intelligence** (macOS 26+), **S1-mini**, or a downloaded **Ollama** model finish rewriting on your Mac. If a cloud polisher is selected while offline, EnviousWispr falls back to the cleaned pre-AI text.
4. **Paste.** Text pastes into your active app while restoring your clipboard, and saves locally to **History**.

**What you say:**
> hi dr martinez I wanted to follow up on my appointment last week um you mentioned a six week checkup and I still need the referral paperwork for the clinic can you send that through the patient portal thanks

**What gets pasted:**
> Hi Dr. Martinez, following up on my appointment last week. You mentioned a six-week checkup, and I still need the referral paperwork for the clinic. Can you send that through the patient portal? Thanks.

## Comparing offline Mac options

- **Built-in Apple Dictation:** Runs locally on supported Apple Silicon Macs for quick typing, but stops after roughly 30 seconds of silence and lacks custom dictionaries, snippets, and one-hour hands-free mode.
- **Cloud dictation and subscription tools:** Upload audio to remote servers, failing without Wi-Fi and tying privacy to vendor retention policies.
- **EnviousWispr:** Always transcribes locally, supports local AI polish and one-hour hands-free recording, and ships free with no account.

See [EnviousWispr vs Apple Dictation](/compare/apple-dictation/) or [compare Mac dictation tools](/compare/).

## Quick offline checklist

1. Install from the [download section](/#download) or run `brew install --cask enviouswispr`.
2. Grant **Microphone** and **Accessibility** permissions and let the **Fast** speech model finish downloading.
3. Under **AI Polish**, pick **EG-1**, **Apple Intelligence** (macOS 26+), **S1-mini**, or a downloaded **Ollama** model and wait for any download to complete before disconnecting.
4. Run one test dictation with Wi-Fi turned off.

Read our [two-minute setup guide](/blog/getting-started-enviouswispr-under-2-minutes/), [why audio stays local](/why-offline/), or [what happens with cloud AI polish](/blog/cloud-ai-polish-not-stored/).

## Frequently asked questions

### Does macOS have a built-in offline dictation option?

Yes. Apple Dictation runs on-device on supported Apple Silicon Macs for short typing, though it lacks custom dictionaries, voice snippets, and one-hour hands-free recording. EnviousWispr always transcribes locally and can keep cleanup and AI polish on your Mac too.

### Can EnviousWispr really work without an internet connection?

Yes, once your chosen models finish downloading. **Fast**, **All Languages**, deterministic cleanup, **EG-1**, supported Apple Intelligence (macOS 26+), **S1-mini**, and downloaded Ollama models all work offline. OpenAI, Gemini, Claude, and Ollama hosted models require internet.

### What happens if I dictate offline while a cloud polisher is selected?

EnviousWispr still captures audio and transcribes locally on your Mac. When cloud polish cannot reach the provider, it falls back to the locally cleaned text from immediately before AI polish so you never lose your words.

### Is there a free offline dictation app for Mac?

Yes. EnviousWispr is free and open source under GPLv3, with no account, usage cap, or subscription. It requires an Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or later. A separate free [Android app](/android/) is also available.
