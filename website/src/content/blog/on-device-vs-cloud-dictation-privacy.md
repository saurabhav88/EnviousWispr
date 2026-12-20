---
title: "On-Device vs Cloud Dictation: Which Is Private on Mac?"
description: "A plain breakdown of where voice audio and transcript text go across on-device dictation, local AI polish, Ollama, and cloud APIs."
topic: privacy-offline
pubDate: 2026-03-23
updatedDate: 2026-12-20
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
    answer: "Audio never leaves your Mac on any setting. Transcript text also stays local with deterministic cleanup, EG-1, Apple Intelligence (on macOS 26+ with Apple Intelligence turned on), S1-mini, or a downloaded Ollama model. Only opt-in cloud polish or cloud EnviousMeet summaries send text to your chosen provider."
  - question: "What happens to my voice recording after EnviousWispr transcribes it?"
    answer: "While you record, EnviousWispr keeps an encrypted audio backup on your Mac and requests deletion of that backup once text is saved. Separately, Save dictation recordings is on by default so you can play dictations back in History until you delete them or change App Settings > Recordings."
  - question: "Are on-device speech models accurate compared to cloud services?"
    answer: "Yes, on Apple Silicon Macs. In our published tests and Mostly Mac's independent seven-app review, local models handled everyday dictation well. Mostly Mac scored EnviousWispr joint first at 8.5 out of 10, and it was the only app to get dictated app names right."
  - question: "Can EnviousWispr run on Intel Macs?"
    answer: "No. EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or later. There is also a separate free Android app for Android 13+ phones with at least 6 GB of memory."
---

Every cloud dictation tool promises your voice data stays safe. When you dictate client emails, HR notes, or product specs, marketing promises matter less than one practical question: where does your audio go, and where does your text go?

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or later with macOS 14 Sonoma or newer under GPLv3, alongside a separate free [Android app](/android/). Because EnviousWispr separates speech recognition from optional AI rewriting, you decide what stays on your Mac and what leaves it.

## Stage 1: Where your voice audio goes

Cloud dictation apps record your microphone, upload that clip to remote servers, transcribe it there, and send text back. That creates three trade-offs:

- **Audio leaves your Mac.** Clips pass through remote servers and subprocessors you cannot inspect.
- **Retention varies by vendor.** Some providers delete audio promptly, while others keep recordings unless you change account defaults.
- **Wi-Fi decides when you can dictate.** Dead hotel Wi-Fi or airplane mode stops dictation completely.

On-device dictation keeps speech recognition on your hardware. EnviousWispr runs all four speech models locally on Apple Silicon: Parakeet Ultra (25 European languages), Cohere Large or Cohere Small (14 languages) and Whisper Large v3 Turbo (99+ languages). Voice audio stays on your Mac across every setting.

While you speak, EnviousWispr writes an encrypted backup on your Mac so an unexpected quit does not lose your take. Once text saves, it requests deletion of that temporary backup. If interrupted first, it tries one recovery on relaunch and then requests deletion. Separately, **Save dictation recordings** is on by default so you can listen back in **History** until you delete recordings or adjust **App Settings** > **Recordings**.

## Stage 2: Where your transcript text goes

After speech turns into text on your Mac, two layers refine it:

1. **Deterministic cleanup (always local).** Filler removal, custom words, **Self-Learning Dictionary** checks, **Snippets**, and number, date, and money rules run locally in plain code. Across 2,064 English formatting test cases, those rules matched 99.7% of expected text ([how we test EnviousWispr](/help/how-we-test-enviouswispr/)).
2. **Optional AI polish (your choice under AI Polish).**

| Polish option | Where text runs | What to know |
|---|---|---|
| **EG-1** | On your Mac | Free model in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+ |
| **Apple Intelligence** | On your Mac | macOS 26+ with Apple Intelligence turned on in System Settings; earlier macOS skips AI polish to local cleanup |
| **S1-mini** | On your Mac | ~484 MB free download for macOS 14+ |
| **Ollama (downloaded)** | On your Mac | Models downloaded directly to your Mac |
| **Ollama (hosted)** | Ollama's servers | Listed under **Runs on Ollama's servers**; uses Ollama sign-in and may need a paid plan |
| **OpenAI, Gemini, Claude** | Provider's servers | Opt-in. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |

With cloud polish enabled, audio still stays on your Mac. Requests travel straight from your Mac to that provider, never through Envious Labs. Each request carries your transcript text, cleanup instructions, applicable custom words, the target app name, and any locked or translation language. It also carries your API key or Ollama sign-in plus ordinary connection details like your IP address.

OpenAI and Gemini receive `"store": false` to ask for no server-side history retention. Claude connects with your key without `"store": false`. Provider API terms govern actual retention; see our [cloud AI polish breakdown](/blog/cloud-ai-polish-not-stored/).

## On-device vs cloud dictation at a glance

| Factor | Cloud Dictation Apps | EnviousWispr (Local) | EnviousWispr (Cloud Opt-In) |
|---|---|---|---|
| **Audio** | Vendor servers | On your Mac | On your Mac |
| **Audio leaves Mac** | Yes | No | No |
| **Transcript text** | Vendor servers | On your Mac | Straight to chosen provider |
| **Recording retention** | Vendor policy | Backup deletion requested; playback recordings in History by default | Backup deletion requested; playback recordings in History by default |
| **Offline use** | None | Full after downloads | Local transcription, basic cleanup, and paste; cloud polish needs internet |
| **Speed** | Network dependent | Sub-second transcription for short dictations; polish scales with length | Sub-second transcription for short dictations; polish adds network time |
| **Cost** | Subscription | Free | Free app; you pay provider |

## Measured accuracy without hype

We publish reproducible measurements in [how we test EnviousWispr](/help/how-we-test-enviouswispr/) rather than quoting vague accuracy slogans. Those cover **1,462 test dictations** grading AI Polish and **2,064 cases** checking deterministic formatting at 99.7%. They also cover **2.0% vs 3.7% word errors** showing why **Faster Transcription** ships off on Fast, and **300 of 300** emoji restores when Apple Intelligence drops emoji.

In an independent seven-app test on an M2 MacBook Pro, the Mostly Mac YouTube channel scored EnviousWispr joint first at 8.5 out of 10. It was also the only app to get dictated app names right.

## What else uses the network

Local audio does not mean zero network activity. EnviousWispr uses the internet only for clear tasks:

- **Updates and downloads** fetch app releases and models you pick.
- **Anonymous usage and crash diagnostics** contain no audio, dictations, custom words, or API keys. Both switches can be turned off under **App Settings** > **Privacy**. With **Share usage metrics** on, filtered Settings search text may be sent if the search finds no results or you choose a sidebar page instead.
- **EnviousMeet summaries** use a separate **Summary engine** setting under **EnviousMeet** > **Summaries**. **EG-M** on 16 GB+ Macs, **Apple Intelligence** on macOS 26+ when turned on, and downloaded Ollama models keep summaries local. Cloud summary engines send transcript text, notes, and meeting details straight to that provider.
- **Send Feedback** sends your message only when you press **Send**, along with a help-article match check on that message.

Read [Privacy Overview](/help/privacy-overview/), [What Data Is Collected](/help/what-data-is-collected/), [how offline dictation works](/blog/macos-dictation-offline-private/), or [compare dictation tools](/compare/).

## Frequently asked questions

### What is the main privacy difference between on-device and cloud dictation?

Cloud dictation apps send microphone audio to remote servers for transcription, so vendor retention policies apply to your recordings. On-device dictation transcribes speech locally on your hardware, so audio never leaves your Mac.

### Does any dictation text ever leave my Mac with EnviousWispr?

Audio never leaves your Mac on any setting. Transcript text also stays local with deterministic cleanup, **EG-1**, **Apple Intelligence** (on macOS 26+ with Apple Intelligence turned on), **S1-mini**, or a downloaded **Ollama** model. Only opt-in cloud polish or cloud EnviousMeet summaries send text to your chosen provider.

### What happens to my voice recording after EnviousWispr transcribes it?

While you record, EnviousWispr keeps an encrypted audio backup on your Mac and requests deletion of that backup once text is saved. Separately, **Save dictation recordings** is on by default so you can play dictations back in **History** until you delete them or change **App Settings** > **Recordings**.

### Are on-device speech models accurate compared to cloud services?

Yes, on Apple Silicon Macs. In our published tests and Mostly Mac's independent seven-app review, local models handled everyday dictation well. Mostly Mac scored EnviousWispr joint first at 8.5 out of 10, and it was the only app to get dictated app names right.

### Can EnviousWispr run on Intel Macs?

No. EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or later. There is also a separate free [Android app](/android/) for Android 13+ phones with at least 6 GB of memory.
