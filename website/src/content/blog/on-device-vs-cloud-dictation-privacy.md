---
title: "On-Device vs Cloud Dictation: Which Is Private on Mac?"
description: "A plain breakdown of where voice audio and transcript text go across on-device dictation, local AI polish, Ollama, and cloud APIs."
topic: privacy-offline
pubDate: 2026-03-23
updatedDate: 2026-12-25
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
    answer: "Cloud dictation apps upload your microphone audio to remote servers for transcription, so vendor retention policies apply to your recordings. On-device dictation transcribes speech locally on your Mac, so your audio never leaves your hardware."
  - question: "Does any dictation text ever leave my Mac with EnviousWispr?"
    answer: "Audio never leaves your Mac on any setting. Transcript text also stays local with fixed-rule cleanup, EG-1, Apple Intelligence on macOS 26+, S1-mini, or a downloaded Ollama model. Only opt-in cloud polish or cloud EnviousMeet summaries send text to your chosen provider."
  - question: "What happens to my voice recording after EnviousWispr transcribes it?"
    answer: "Your voice recording stays on your Mac. By default, Save new dictation audio keeps playback clips locally in History until you delete them or change App Settings > Recordings. See our Privacy Overview and History help pages for full retention details."
  - question: "Are on-device speech models accurate compared to cloud services?"
    answer: "Yes, on Apple Silicon Macs. In our December 2026 public cleanup benchmark on 1,462 English dictations, EG-1 scored 96.8%, EG-1 Mini scored 95.6%, and EG-1 Micro scored 92.4%. Mostly Mac's independent September 2026 seven-app review also scored EnviousWispr joint first at 8.5 out of 10."
  - question: "Can EnviousWispr run on Intel Macs?"
    answer: "No. EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or later. There is also a separate free Android app (Android 13+, 64-bit ARM, 6 GB+ memory) that keeps your own keyboard and includes EG-1 Micro, Cohere Small, Self-Learning Dictionary, and Snippets."
---

When you dictate a client contract summary or an HR note, a privacy badge on a marketing page doesn't tell you much. What actually matters is two separate questions: does your voice recording leave your laptop, and does the transcript leave your laptop?

Because EnviousWispr keeps speech recognition separate from AI rewriting, you get clear control over both. Built for Apple Silicon Macs (M1 or later, macOS 14 Sonoma or newer) and released free and open source under GPLv3 with no account or subscription, it transcribes everything on your Mac. There is also a separate free [Android app](/android/) ([phone requirements](/help/android-phone-requirements/)) that lets you keep your existing keyboard while adding **EG-1 Micro** cleanup, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** ([compare Android offline voice-to-text apps](/compare/best-offline-voice-to-text-android/)).

## Where your voice audio goes

Cloud dictation apps capture your microphone, upload that audio clip to remote servers, transcribe it there, and send text back. That architecture comes with three trade-offs:

- **Audio leaves your Mac.** Recordings travel through remote servers and third-party vendors you can't inspect.
- **Retention depends on vendor defaults.** Some services purge recordings quickly, while others retain audio unless you hunt down account settings.
- **No Wi-Fi means no dictation.** A flight or dead hotel network stops your voice input completely.

On-device dictation keeps speech recognition on your hardware. EnviousWispr runs four speech models locally on Apple Silicon: Parakeet Ultra (25 European languages), Cohere Large (14 languages), Cohere Small (14 languages), and Whisper (99+ languages, Whisper Large v3 Turbo under the hood). See [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/) for speed and language details. Across every setting, your voice audio stays on your Mac.

**Save new dictation audio** is on by default under **App Settings > Recordings** so you can listen back on your **Dictations** cards in **History** until you delete them or shorten your keep period ([Play back your dictations](/help/transcript-history/#play-back-your-dictations), [Privacy Overview](/help/privacy-overview/)).

## Where your transcript text goes

Say you're summarizing a client contract after a call. After your Mac turns speech into text, two layers shape the draft:

1. **Fixed-rule cleanup (always local).** Plain code rules strip filler words, apply your custom words, run **Self-Learning Dictionary** and **Snippets**, and format numbers, dates, and money on your Mac. Across 2,064 English formatting test cases, those rules matched 99.7% of expected text ([how we test EnviousWispr](/help/how-we-test-enviouswispr/)).
2. **AI polish (your choice under AI Polish).** Pick our own free on-device **EG-1** models (**EG-1** 96.8%, **EG-1 Mini** 95.6%, and **EG-1 Micro** 92.4% on our 1,462-case English cleanup test at [public cleanup benchmarks](/benchmarks/), distributed in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) under the EG-1 Community Model License) to keep that client summary completely local, or pick an opt-in cloud model with your own key or sign-in:

| Polish option | Where text runs | What to know |
|---|---|---|
| **EG-1** | On your Mac | Our own free on-device cleanup models in three sizes for macOS 14+ (EG-1 Community Model License) |
| **Apple Intelligence** | On your Mac | Free on supported Macs with macOS 26+ when turned on in System Settings; earlier macOS skips to local cleanup |
| **S1-mini** | On your Mac | ~484 MB free download for macOS 14+ |
| **Ollama (downloaded)** | On your Mac | Local models pulled to your Mac stay offline |
| **Ollama (hosted)** | Ollama's servers | Listed under **Runs on Ollama's servers**; needs Ollama sign-in and may need a paid plan |
| **OpenAI, Gemini, or Claude** | Provider's servers | Opt-in. OpenAI uses an eligible ChatGPT Plus or Pro plan or your own API key; Gemini and Claude use your own API key. |

With cloud polish enabled, audio still stays on your Mac. Requests go straight from your Mac to your chosen provider, never through Envious Labs. For a dictation, the request carries your transcript text, cleanup instructions, applicable custom words, the target app name, any locked or translation language, your API key or sign-in, and ordinary network details like your IP address. For a file you run through **Transcribe a File**, custom words and the app name are not sent ([AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/)).

OpenAI and Gemini receive `"store": false` to ask for no server-side history retention; Claude connects with your key without `"store": false`. Provider API terms govern actual retention, covered in our [cloud AI polish breakdown](/blog/cloud-ai-polish-not-stored/).

## Side by side

| Factor | Cloud Dictation Apps | EnviousWispr (Local) | EnviousWispr (Cloud Opt-In) |
|---|---|---|---|
| **Audio** | Vendor servers | On your Mac | On your Mac |
| **Audio leaves Mac** | Yes | No | No |
| **Transcript text** | Vendor servers | On your Mac | Straight to chosen provider |
| **Recording retention** | Vendor policy | Local playback clips in **History** by default ([History](/help/transcript-history/)) | Local playback clips in **History** by default ([History](/help/transcript-history/)) |
| **Offline use** | None | Full after downloads | Local transcription, basic cleanup, and paste; cloud polish needs an internet connection |
| **Speed** | Network dependent | Sub-second transcription for short dictations; polish scales with length | Sub-second transcription for short dictations; polish adds network time |
| **Cost** | Subscription | Free | Free app; you pay provider |

## How we checked accuracy

In our December 2026 public cleanup benchmark on **1,462 English dictations**, **EG-1** scored 96.8%, **EG-1 Mini** scored 95.6%, and **EG-1 Micro** scored 92.4% ([public cleanup benchmarks](/benchmarks/)). We also publish reproducible pipeline checks in [how we test EnviousWispr](/help/how-we-test-enviouswispr/): **2,064 cases** checking fixed-rule formatting at 99.7%, **2.0% vs 3.7% word errors** showing why **Faster Transcription** ships off on **Parakeet Ultra**, and **300 of 300** emoji restores when Apple Intelligence drops emoji.

In an independent September 2026 seven-app dictation test on an M2 MacBook Pro, the Mostly Mac YouTube channel scored EnviousWispr joint first at 8.5 out of 10, and it was the only app tested to get dictated app names right.

## What else uses the network

Your voice stays on your Mac, and the app only uses the internet for a few clear jobs:

- **Updates and downloads** fetch app releases and models you pick.
- **Diagnostics and privacy controls** live under **App Settings > Privacy** and contain no audio, dictations, custom words, or API keys. See [What Data Is Collected](/help/what-data-is-collected/) for full details on optional metrics, crash reports, and non-dictation exceptions.
- **EnviousMeet summaries** use their own **Summary engine** under **EnviousMeet > Summaries**, so turning off dictation's AI Polish doesn't turn off cloud summaries. **EG-M** (16 GB+ memory), **Apple Intelligence**, and downloaded Ollama keep summaries local; cloud summary engines send meeting transcript text and context straight to your chosen provider ([EnviousMeet: Record a Meeting](/help/enviousmeet-record-a-meeting/)).
- **Send Feedback** sends only a support message you choose to submit. See [Sending Feedback](/help/sending-feedback/) for how help suggestions and reports work.

Read [Privacy Overview](/help/privacy-overview/), check [how offline dictation works](/blog/macos-dictation-offline-private/), or [compare dictation tools](/compare/).

## Frequently asked questions

### What is the main privacy difference between on-device and cloud dictation?

Cloud dictation apps upload your microphone audio to remote servers for transcription, so vendor retention policies apply to your recordings. On-device dictation transcribes speech locally on your Mac, so your audio never leaves your hardware.

### Does any dictation text ever leave my Mac with EnviousWispr?

Audio never leaves your Mac on any setting. Transcript text also stays local with fixed-rule cleanup, **EG-1**, **Apple Intelligence** on macOS 26+, **S1-mini**, or a downloaded **Ollama** model. Only opt-in cloud polish or cloud EnviousMeet summaries send text to your chosen provider.

### What happens to my voice recording after EnviousWispr transcribes it?

Your voice recording stays on your Mac. By default, **Save new dictation audio** keeps playback clips locally in **History** until you delete them or change **App Settings > Recordings**. See [Privacy Overview](/help/privacy-overview/) and [History](/help/transcript-history/) for full retention details.

### Are on-device speech models accurate compared to cloud services?

Yes, on Apple Silicon Macs. In our December 2026 public cleanup benchmark on 1,462 English dictations, **EG-1** scored 96.8%, **EG-1 Mini** scored 95.6%, and **EG-1 Micro** scored 92.4% ([benchmarks](/benchmarks/)). Mostly Mac's independent September 2026 seven-app review also scored EnviousWispr joint first at 8.5 out of 10.

### Can EnviousWispr run on Intel Macs?

No. EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or later. There is also a separate free [Android app](/android/) ([phone requirements](/help/android-phone-requirements/)) that keeps your own keyboard and includes **EG-1 Micro**, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** ([compare Android offline voice-to-text apps](/compare/best-offline-voice-to-text-android/)).
