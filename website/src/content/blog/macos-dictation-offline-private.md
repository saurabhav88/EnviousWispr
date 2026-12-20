---
title: "How Offline Dictation Works on Mac and What Stays On Device"
description: "What runs offline on Mac dictation, what still needs an internet connection, and how EnviousWispr handles speech, polish, and hands-free input."
topic: privacy-offline
pubDate: 2026-03-11
updatedDate: 2026-12-20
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
    answer: "Yes, once your chosen models finish downloading. All four speech models, deterministic cleanup, EG-1, Apple Intelligence (on macOS 26+ with Apple Intelligence turned on), S1-mini, and downloaded Ollama models all work offline. OpenAI, Gemini, Claude, and Ollama hosted models require internet."
  - question: "What happens if I dictate offline while a cloud polisher is selected?"
    answer: "EnviousWispr still captures audio and transcribes locally on your Mac. When cloud polish cannot reach the provider, it falls back to the locally cleaned text from immediately before AI polish so you never lose your words."
  - question: "Is there a free offline dictation app for Mac?"
    answer: "Yes. EnviousWispr is free and open source under GPLv3, with no account, usage cap, or subscription. It requires an Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or later. A separate free Android app is also available."
---

When Wi-Fi drops on a flight, or when you dictate private notes in a quiet room, voice input should keep working. It should not stall or send your microphone audio off your computer.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/). Because speech recognition always runs locally on your Mac, the core workflow keeps working offline once your models finish downloading.

## What runs offline vs what needs internet

EnviousWispr separates speech recognition from optional AI rewriting, so each part has a clear boundary:

| Feature | Works offline? | How it behaves |
|---|---|---|
| **Speech models (Parakeet Ultra, Cohere Large, Cohere Small, Whisper)** | Yes | Run locally on your Mac once downloaded. Voice audio never leaves your Mac. |
| **Cleanup, Dictionary & Snippets** | Yes | Filler removal, number/date formatting, custom words, **Self-Learning Dictionary**, and **Snippets** run locally. |
| **EG-1 & S1-mini** | Yes | Download once on macOS 14+ and polish locally on your Mac. |
| **Apple Intelligence** | Yes | Built into macOS 26+ when Apple Intelligence is turned on in System Settings; earlier macOS skips to local basic cleanup. |
| **Ollama (downloaded models)** | Yes | Models downloaded to your Mac run locally without internet. |
| **Ollama (hosted models)** | No | Listed under **Runs on Ollama's servers**; sends text to Ollama and requires sign-in. |
| **OpenAI, Gemini, Claude polish** | No | Sends transcript text directly to that provider. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |
| **Record and translate** | No | Translates into 100 languages via an eligible cloud AI Polish model; greyed out with local polish. |
| **Transcribe a File** | Yes (local mode) | File transcription and speaker labels always run locally; local cleanup/polish work offline, while cloud file polish needs internet. |
| **EnviousMeet (for Mac)** | Yes (local mode) | Recording, transcripts, speaker labels, and on-Mac summaries (**EG-M** with 16 GB+ memory, Apple Intelligence on macOS 26+ when turned on, or downloaded Ollama) work offline; cloud summaries need internet. |

Initial model downloads and update checks still need internet. Anonymous usage and crash diagnostics contain no dictated words or audio and can be switched off under **App Settings** > **Privacy**.

## How offline dictation works day to day

1. **Record.** Hold Right Option to speak, or double-press your keybind to lock hands-free recording for up to an hour. You can also press Space while holding a standalone modifier key. While the mic stays awake from a recent dictation, a half-second pre-roll buffer catches your opening syllable.
2. **Audio handling.** An encrypted backup protects audio on your Mac while recording, and deletion is requested once text saves. By default, **Save dictation recordings** is also on under **App Settings** > **Recordings** so playback clips remain in local **History** until you delete them.
3. **Transcribe.** Parakeet Ultra covers 25 European languages with sub-second transcription for short dictations. Cohere Large and Cohere Small cover 14 languages, and Whisper Large v3 Turbo runs on the GPU for 99+ languages.
4. **Clean up and polish.** Local rules strip fillers, format dates and numbers, and apply custom words first. **EG-1** ([three sizes](/blog/meet-the-new-eg-1-three-sizes/)), **Apple Intelligence** on macOS 26+ with Apple Intelligence turned on, **S1-mini**, or a downloaded **Ollama** model polish text on your Mac. If a cloud polisher is picked while offline, EnviousWispr delivers the cleaned pre-AI text instead.
5. **Paste.** EnviousWispr delivers text to the field where recording started. For a successful clipboard paste into a local app, **Restore clipboard after paste** normally puts your previous clipboard back. If an app blocks paste, it leaves text on your clipboard and alerts you, though some apps do not confirm missed pastes.

**What you say:**
> hi dr martinez I wanted to follow up on my appointment last week um you mentioned a six week checkup and I still need the referral paperwork for the clinic can you send that through the patient portal thanks

**What gets pasted:**
> Hi Dr. Martinez, following up on my appointment last week. You mentioned a six-week checkup, and I still need the referral paperwork for the clinic. Can you send that through the patient portal? Thanks.

## Comparing offline Mac options

- **Built-in Apple Dictation:** Runs locally on supported Apple Silicon Macs for short typing. It stops after roughly 30 seconds of silence and lacks custom dictionaries, snippets, and one-hour hands-free mode.
- **Cloud dictation and subscription tools:** Upload audio to remote servers, failing without Wi-Fi and tying privacy to vendor retention policies.
- **EnviousWispr:** Always transcribes locally, offers local AI polish and one-hour hands-free recording, and ships free with no account.

See [EnviousWispr vs Apple Dictation](/compare/apple-dictation/) or [compare Mac dictation tools](/compare/).

## Quick offline checklist

1. Install from the [download section](/#download) or run `brew install --cask enviouswispr`.
2. Grant **Microphone** and **Accessibility** permissions and let your chosen speech model finish downloading.
3. Under **AI Polish**, choose **EG-1**, **Apple Intelligence** on macOS 26+ with Apple Intelligence turned on, **S1-mini**, or a downloaded **Ollama** model. Wait for any download to finish before going offline.
4. Run one test dictation with Wi-Fi switched off.

Read our [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/), [why audio stays local](/why-offline/), or [what happens with cloud AI polish](/blog/cloud-ai-polish-not-stored/).

## Frequently asked questions

### Does macOS have a built-in offline dictation option?

Yes. Apple Dictation runs on-device on supported Apple Silicon Macs for short typing, though it lacks custom dictionaries, voice snippets, and one-hour hands-free recording. EnviousWispr always transcribes locally and can keep cleanup and AI polish on your Mac too.

### Can EnviousWispr really work without an internet connection?

Yes, once your chosen models finish downloading. All four speech models, deterministic cleanup, **EG-1**, **Apple Intelligence** (on macOS 26+ with Apple Intelligence turned on), **S1-mini**, and downloaded Ollama models all work offline. OpenAI, Gemini, Claude, and Ollama hosted models require internet.

### What happens if I dictate offline while a cloud polisher is selected?

EnviousWispr still captures audio and transcribes locally on your Mac. When cloud polish cannot reach the provider, it falls back to the locally cleaned text from immediately before AI polish so you never lose your words.

### Is there a free offline dictation app for Mac?

Yes. EnviousWispr is free and open source under GPLv3, with no account, usage cap, or subscription. It requires an Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or later. A separate free [Android app](/android/) is also available.
