---
title: "EnviousMeet: Free, Private Meeting Notes With No Bot"
description: "Record calls and in-person meetings on your Mac with no bot joining the room. Audio and transcripts stay local, free and open source inside EnviousWispr."
topic: getting-started
pubDate: 2026-12-19
tags: ["enviousmeet", "meeting notes", "privacy", "macos", "open source"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "free private meeting notes mac"
  - "ai meeting notes without a bot"
  - "enviousmeet"
  - "offline meeting transcription mac"
  - "record calls privately mac"
faqs:
  - question: "Does a meeting bot join my Zoom, Teams, or Google Meet call?"
    answer: "No. EnviousMeet captures your microphone and your Mac's call sound directly, so no notetaker bot ever joins your call or appears in the participant list."
  - question: "What do I need to run EG-M meeting summaries locally?"
    answer: "EG-M runs on your Mac and requires 16 GB or more of memory. On Macs under 16 GB, you can use Apple Intelligence on macOS 26 or later, a downloaded Ollama model, or your own OpenAI, Gemini, or Claude API key."
  - question: "Does EnviousMeet follow my mute button and identify speakers?"
    answer: "Yes. With Accessibility permission on, it leaves your voice out while you are muted in the Zoom app, Microsoft Teams app, and Google Meet in Chrome or Safari. When call sound has speech, your mic is labeled You, and callers get numbered labels or real names from supported apps when evidence is sufficient."
  - question: "Do I need consent before recording a meeting?"
    answer: "Yes. Recording laws vary by place, and many jurisdictions require everyone on a call or in a room to agree before you record. You are responsible for telling people and getting consent where the law requires it."
---

Waiting for a recording bot to sit in the meeting lobby or paying monthly per-seat fees for call notes gets tiring fast. **EnviousWispr** is a free, open-source (**GPLv3**) dictation app for Apple Silicon Macs (macOS 14 Sonoma or later, with a separate Android app), and its built-in **EnviousMeet** feature brings meeting notes directly to your Mac.

No bot joins your call. Your audio stays on your Mac, and transcripts are written on your Mac. Everything is free and open source (**GPLv3**), built inside the dictation app you already use.

EnviousMeet is currently in **Beta** (tagged **Beta** in the sidebar) and runs inside the EnviousWispr Mac app.

## Mic, call sound, and in-person meetings

Because EnviousMeet records audio on your Mac rather than dialing into calls, nobody sees a bot join.

- **Microphone and call sound:** On **macOS 14.2 or later**, EnviousMeet captures your microphone alongside the call sound your Mac plays (including with AirPods), without recording your screen. Below macOS 14.2, only your microphone is recorded.
- **In-person meetings:** Start a recording from the menu bar (**Start Meeting Recording**) or **History** > **Meetings** (**Record a meeting**). When call sound has no speech, voices the app can tell apart receive numbered speaker labels.
- **Optional call offers:** Under **EnviousMeet** > **General** > **When a call starts**, pick **Ask**, **Start by itself**, or **Off** (requires Accessibility permission). It detects calls in Zoom, Teams, FaceTime, Webex, Slack, and browser meetings like Google Meet; start listen-only webinars manually from the menu bar. See [EnviousMeet: When a Call Starts](/help/enviousmeet-when-a-call-starts/).

## Mute-following, live words, and real speaker names

EnviousMeet keeps transcripts readable during the call and accurate afterwards:

- **Follows your mute button:** **Leave my voice out when I'm muted** is enabled by default under **General** (requires Accessibility permission) for the **Zoom app**, **Microsoft Teams app**, and **Google Meet in Chrome or Safari**. While muted, your microphone stays out of the recording, live words, transcript, and summary while other speakers stay recorded. It never mutes you in the call itself, and a few seconds around a mute toggle can carry over.
- **Live words and live speaker labels:** Under **EnviousMeet** > **Transcription**, choose **Apple** (macOS 26+, per-language downloads) or **Universal** (one download, runs on any Mac supporting EnviousWispr, listens for 99 languages excluding Cantonese) for **Live Preview**. With live words, call sound, and the **Speaker labels** download ready, live text groups into turns. When call sound has speech, your mic is marked **You** (with or without headphones), and other voices get `Speaker 1`, `Speaker 2`, or `Call`.
- **Speaker names:** In the Zoom app, Teams app, Google Meet, and Teams and Zoom on the web, EnviousMeet shows real speaker names when there is enough evidence, and never guesses.
- **Full transcript:** After stopping, Parakeet (25 European languages) or Whisper Large v3 Turbo (99+ languages) writes the complete local transcript.

## Notes, playback, and M4A export

Open finished calls under **History** > **Meetings** to view the transcript beside **Your notes** (including **Mark moment** and **Action item** buttons while recording). EnviousWispr stores a smaller checked copy of the recording locally for the retention period in **App Settings** > **Recordings**. From the `···` menu, click **Save audio…** to export a single M4A file, **Transcribe again with** to re-run another local speech engine, or **Delete recording, keep text** to free space while preserving transcripts and notes.

## EG-M and your choice of summary engine

Summary engines live under **EnviousMeet** > **Summaries**, separate from dictation AI Polish:

- **EG-M (on your Mac):** Introduced in v2.6.3, **EG-M** is our downloadable on-Mac summary model built on **Gemma 4 12B** under the **Apache 2.0** license. It requires **16 GB or more memory** (smaller Macs display **Requires 16 GB memory**). EG-M runs in its own separate helper so summarizing a call never pauses **EG-1** or **S1-mini** dictation polish. History shows a progress bar (`Reading transcript…`, `Summarizing part N of M…`, `Writing summary…`, `Checking numbers and notes…`) and falls back to **Highlights** quoted from the transcript if a full summary cannot finish.
- **Apple Intelligence (on your Mac):** Free on macOS 26 or later (long meetings summarize in parts when needed).
- **Ollama (local or hosted):** **Models downloaded to your Mac** stay local and free (requires Ollama 0.12.6+). **Ollama hosted models** send transcript text and details to Ollama's servers.
- **Cloud APIs (your own key):** Opt-in **OpenAI, Gemini, or Claude** summaries send transcript text, notes, optional **About you** details, and meeting details straight from your Mac under your own API key, never through Envious Labs.

## Calendar naming and consent

Under **General**, **Name meetings from my calendar** reads matching calendar events (within 10 minutes of start, skipping all-day events) to name meetings and list invited attendees. Calendar access is read-only and never starts or triggers call recording. Otherwise meetings are named from the summary or call app and date.

Because recording laws differ by jurisdiction and often require everyone's agreement, EnviousMeet asks you before your first recording to confirm you will inform participants and obtain consent where required by law.

Take the tour on the [EnviousMeet page](/meetings/) or follow setup in [EnviousMeet: Record a Meeting](/help/enviousmeet-record-a-meeting/).
