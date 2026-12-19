---
title: "On-Device vs Cloud Dictation: Which Is Private on Mac?"
description: "An architectural breakdown of where voice audio and transcript text go across on-device dictation, local AI polish, Ollama, and cloud APIs."
topic: privacy-offline
pubDate: 2026-03-23
updatedDate: 2026-12-19
tags: ["privacy", "dictation", "on-device", "speech-to-text", "macos"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "on-device vs cloud dictation"
  - "private dictation mac"
  - "where does dictation data go"
  - "local speech to text privacy"
  - "cloud ai polish privacy"
faqs:
  - question: "What is the main privacy difference between on-device and cloud dictation?"
    answer: "Cloud dictation apps send microphone audio to remote servers for transcription, so vendor retention policies apply to your recordings. On-device dictation transcribes speech locally on your hardware, so audio never leaves your Mac."
  - question: "Does any dictation text ever leave my Mac with EnviousWispr?"
    answer: "Audio never leaves your Mac on any setting. Transcript text also stays local with deterministic cleanup, EG-1, Apple Intelligence (macOS 26+), S1-mini, or a downloaded Ollama model. Only opt-in cloud polish or cloud EnviousMeet summaries send text to your chosen provider."
  - question: "What happens to my voice recording after EnviousWispr transcribes it?"
    answer: "While you record, EnviousWispr keeps an encrypted audio backup on your Mac. Once text is saved, the app requests deletion of that backup. Finished transcripts stay in History on your Mac until you delete them."
  - question: "Are on-device speech models accurate compared to cloud services?"
    answer: "Yes, on Apple Silicon Macs. In our published tests and Mostly Mac's independent seven-app review (joint first at 8.5/10, and the only app to get dictated app names right), local models handled everyday dictation accurately."
  - question: "Can EnviousWispr run on Intel Macs?"
    answer: "No. EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or later. There is also a separate free Android app for Android 13+ phones with at least 6 GB of memory."
---

Every cloud dictation service promises your data is handled securely. The real architectural question is simpler: **where does your voice audio go, and where does your transcript text go?**

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs (M1 or later, macOS 14+), with a separate free [Android app](/android/). Because transcription and AI cleanup are separate steps, what stays on your Mac depends on how each step runs.

## Stage 1: Where audio goes (speech-to-text)

Commercial cloud dictation apps record from your mic, upload audio to remote servers, transcribe it there, and return text:

- **Audio leaves your hardware.** Recordings pass through external servers and subprocessors you cannot inspect.
- **Retention policies vary.** Some providers drop audio promptly; others retain clips for diagnostics or training unless opted out.
- **Internet dependency.** Outages or weak Wi-Fi stop dictation cold.

On-device dictation keeps transcription local. In EnviousWispr, both speech engines run directly on your Mac: **Fast** (Parakeet Ultra, 25 European languages) and **All Languages** (Whisper Large v3 Turbo, 99+ languages). Audio **never** leaves your Mac on any setting.

During capture, EnviousWispr keeps an encrypted backup of the recording on your Mac so an unexpected quit does not lose your take. Once text is safely saved, the app requests deletion of that backup (or makes one recovery attempt on relaunch if interrupted, then requests deletion). Finished transcripts stay in **History** on your Mac until you delete them.

## Stage 2: Where text goes (cleanup and AI polish)

Once your voice becomes text on your Mac, two layers refine it:

1. **Deterministic cleanup (always local).** Filler removal, custom words, **Self-Learning Dictionary** checks, **Snippets**, and number, date, and money formatting run locally in plain code (99.7% pass rate across 2,064 English formatting cases in [how we test EnviousWispr](/help/how-we-test-enviouswispr/)).
2. **Optional AI polish (your choice under AI Polish).**
   - **On this Mac:** **EG-1** (our own free model for macOS 14+ in [three sizes](/blog/meet-the-new-eg-1-three-sizes/)), **Apple Intelligence** (macOS 26+ when enabled), **S1-mini** (~484 MB, macOS 14+), and **Ollama models downloaded to your Mac** (free and local).
   - **Cloud providers (opt-in):** **OpenAI**, **Gemini**, or **Claude** with your own API key, or **Ollama hosted models** (listed separately under **Runs on Ollama's servers**, requiring Ollama sign-in and sometimes a paid plan).

With cloud polish, audio still stays on your Mac. The provider receives only the transcript text, cleanup instructions, any custom words needed, target app name, and your locked or translation language when applicable. Requests go directly from your Mac to that provider (never through Envious Labs). OpenAI and Gemini include `"store": false` to request no history retention; Claude uses your key without `"store": false`. Provider terms govern actual retention; see our [cloud AI polish breakdown](/blog/cloud-ai-polish-not-stored/).

## On-device vs cloud dictation at a glance

| Factor | Cloud Dictation Apps | EnviousWispr (Local) | EnviousWispr (Cloud Opt-In) |
|---|---|---|---|
| **Audio** | Vendor servers | On your Mac | On your Mac |
| **Audio leaves Mac** | Yes | No | No |
| **Transcript text** | Vendor servers | On your Mac | Directly to chosen provider |
| **Recording backup** | Vendor policy | Encrypted backup; deletion requested | Encrypted backup; deletion requested |
| **Offline** | None | Full after downloads | Transcription only |
| **Speed** | Network dependent | Sub-second transcription; polish scales with length | Sub-second transcription; polish adds network time |
| **Cost** | Subscription | Free | Free app; you pay provider |

## Measured accuracy without hype

Rather than citing generic error figures, we publish reproducible results in [how we test EnviousWispr](/help/how-we-test-enviouswispr/): **1,462 test dictations** grading AI Polish, **2,064 cases** checking deterministic formatting (99.7% pass rate), **2.0% vs 3.7% word errors** explaining why **Faster Transcription** ships off by default on Fast, and **300 of 300** emoji restores when Apple Intelligence drops emoji. In an independent seven-app test on an M2 MacBook Pro by the Mostly Mac YouTube channel, EnviousWispr tied for first overall (8.5/10) and was the only app to get dictated app names right.

## What else uses the network?

Keeping audio local does not mean zero network traffic:

- **Updates and model downloads** fetch app releases and models you pick.
- **Anonymous usage and crash data** can both be switched off under **App Settings** > **Privacy** (neither sends audio, dictations, custom words, or API keys; unmatched Settings searches are filtered if metrics stay on).
- **EnviousMeet summaries** use a separate **Summary engine** setting under **EnviousMeet** > **Summaries**. **EG-M** (16 GB+ memory), Apple Intelligence (macOS 26+), and downloaded Ollama models keep summaries local; cloud engines send the meeting transcript, notes, and meeting details directly to that provider.
- **Send Feedback** sends your message only when you submit a report (plus a help-article check on that message).

Read [Privacy Overview](/help/privacy-overview/), [What Data Is Collected](/help/what-data-is-collected/), [how offline dictation works](/blog/macos-dictation-offline-private/), or [compare dictation tools](/compare/).

## Frequently asked questions

### What is the main privacy difference between on-device and cloud dictation?

Cloud dictation apps send microphone audio to remote servers for transcription, so vendor retention policies apply to your recordings. On-device dictation transcribes speech locally on your hardware, so audio never leaves your Mac.

### Does any dictation text ever leave my Mac with EnviousWispr?

Audio never leaves your Mac on any setting. Transcript text also stays local with deterministic cleanup, **EG-1**, Apple Intelligence (macOS 26+), **S1-mini**, or a downloaded **Ollama** model. Only opt-in cloud polish or cloud EnviousMeet summaries send text to your chosen provider.

### What happens to my voice recording after EnviousWispr transcribes it?

While you record, EnviousWispr keeps an encrypted audio backup on your Mac. Once text is saved, the app requests deletion of that backup. Finished transcripts stay in **History** on your Mac until you delete them.

### Are on-device speech models accurate compared to cloud services?

Yes, on Apple Silicon Macs. In our published tests and Mostly Mac's independent seven-app review (joint first at 8.5/10, and the only app to get dictated app names right), local models handled everyday dictation accurately.

### Can EnviousWispr run on Intel Macs?

No. EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or later. There is also a separate free [Android app](/android/) for Android 13+ phones with at least 6 GB of memory.
