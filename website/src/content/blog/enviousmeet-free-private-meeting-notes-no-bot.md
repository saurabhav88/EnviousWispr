---
title: "EnviousMeet: Free, Private Meeting Notes With No Bot"
description: "Record calls and in-person meetings on your Mac with no bot joining. Audio stays on your Mac and transcripts are written locally; optional cloud summaries send meeting text and details to your chosen provider."
topic: getting-started
pubDate: 2026-12-19
updatedDate: 2026-12-20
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
    answer: "EG-M runs on your Mac and requires 16 GB or more of memory. On Macs under 16 GB, you can use Apple Intelligence on macOS 26 or later with Apple Intelligence turned on, a downloaded Ollama model, or a cloud option like OpenAI, Gemini, Claude, or a hosted Ollama model, which sends your transcript, notes, and meeting details to that provider. Even if Your name is blank, a cloud summary can include your name from the calendar invite or your macOS account."
  - question: "Does EnviousMeet follow my mute button and label speakers?"
    answer: "Yes, when EnviousMeet can confirm you are muted. With Accessibility permission on, it leaves your voice out while the Zoom app, Microsoft Teams app, or Google Meet in Chrome or Safari shows you muted; if it cannot read your mute button, it keeps recording your microphone. With live words, call sound, and the Speaker labels download ready, live call words show under Speaker until assigned a numbered label or supported app name. In finished transcripts, when call sound contains speech, your microphone is marked You and call voices get numbered labels, supported app names, or Call; when call sound contains no speech, separable voices get numbered labels."
  - question: "Do I need consent before recording a meeting?"
    answer: "Yes. Recording laws vary by place, and many jurisdictions require everyone on a call or in a room to agree before you record. You are responsible for telling people and getting consent where the law requires it."
---

Waiting for a recording bot to sit in the meeting lobby gets old fast. Paying monthly per-seat fees to keep notes from your own calls is worse.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs, with a separate free Android app. Inside the Mac app, **EnviousMeet** (tagged **Beta** in the sidebar) builds private meeting notes straight into the tool you already use.

No bot joins your call. Your audio stays on your Mac, and your transcript is written on your Mac. Summaries stay local too with EG-M, Apple Intelligence, or a downloaded Ollama model. If you choose a cloud summary engine, including a hosted Ollama model, your transcript, notes, and meeting or calendar details go straight to that provider under your account. Even if **Your name** is blank, a cloud summary can include your name from the calendar invite or your macOS account.

| At a glance | Details |
| --- | --- |
| License | Free and open source under GPLv3 |
| Mac support | Apple Silicon M1 or later on macOS 14 Sonoma or later |
| Call sound & prompts | Requires macOS 14.2 or later |
| Android app | Separate free dictation app; EnviousMeet runs in the Mac app |

## Mic, call sound, and in-person meetings

Because EnviousMeet records audio on your Mac instead of dialing in, nobody sees a bot join.

- **Microphone and call sound:** On macOS 14.2 or later, EnviousMeet records your mic and your Mac's call sound together, including over AirPods, without recording your screen. Below macOS 14.2, only your mic is recorded.
- **In-person meetings:** Start from the menu bar with **Start Meeting Recording**, or open **History** > **Meetings** and click **Record a meeting**. When call sound has no speech, separable voices get numbered labels.
- **Optional call offers:** Under **EnviousMeet** > **General** > **When a call starts**, choose **Ask**, **Start by itself**, or **Off**. Detecting calls requires macOS 14.2 or later, completed EnviousMeet setup, and Accessibility permission. It notices Zoom, Teams, FaceTime, Webex, Slack, and browser meetings like Google Meet. For most browser calls, keep the meeting page in the active tab of the front window when the call starts. Start listen-only webinars manually from the menu bar. See [EnviousMeet: When a Call Starts](/help/enviousmeet-when-a-call-starts/).

## Mute-following, live words, and speaker labels

EnviousMeet keeps transcripts readable during the call and accurate once you hang up.

- **Follows your mute button:** **Leave my voice out when I'm muted** starts on under **General** with Accessibility permission. It supports the Zoom app, Microsoft Teams app, and Google Meet in Chrome or Safari. When EnviousMeet can confirm the supported app shows you muted, your mic stays out of the recording, live words, transcript, and summary while callers keep recording. If it cannot read your mute button, it keeps recording your mic so nothing is lost. It never mutes you in the call, though a few seconds around a toggle can carry over.
- **Live words:** Under **EnviousMeet** > **Transcription**, choose **Apple** or **Universal** for **Live Preview**. Apple uses macOS 26+ on-Mac recognition with per-language downloads. Universal is one download for any supported Mac and listens for 99 languages, excluding Cantonese.
- **Live vs. finished speaker labels:** Once live words, call sound, and the **Speaker labels** download are ready, your mic shows as **You**. Live call words appear under **Speaker** first, then move into numbered labels like **Speaker 1** or real names from supported apps when evidence is enough. Name support covers the Zoom app, Teams app, Google Meet, and Teams and Zoom on the web.
- **Full local transcript:** When you stop, the speech model you choose writes the full transcript on your Mac: Parakeet Ultra, Cohere Large, Cohere Small or Whisper. EnviousMeet can use another model on your Mac if your choice is missing or does not know the set language. Parakeet Ultra covers 25 European languages, Cohere Large and Cohere Small cover 14, and Whisper covers 99+ languages. When call sound contains speech, everything the microphone hears is labeled **You**. Call voices get numbered labels or supported names when they can be distinguished, and **Call** otherwise. When call sound contains no speech, separable voices get numbered labels.

## Notes, playback, and M4A export

Open finished calls under **History** > **Meetings** to read the transcript beside **Your notes**. During a call, **Mark moment** drops a timed marker and **Action item** flags a note as a task.

EnviousWispr keeps a smaller checked copy locally for the retention period in **App Settings** > **Recordings**. While that recording is still kept, open the `···` menu to choose **Save audio…** (export one M4A file), **Transcribe again with** (re-run another local engine), or **Delete recording, keep text** (save space).

## EG-M and your choice of summary engine

Summary engines live under **EnviousMeet** > **Summaries**, separate from dictation AI Polish.

| Summary engine | Where it runs | What to know |
| --- | --- | --- |
| **EG-M** | On your Mac | Built on Gemma 4 12B under Apache 2.0. Needs 16 GB+ memory and runs in a separate helper so dictation polish never pauses. |
| **Apple Intelligence** | On your Mac | Free on macOS 26 or later with Apple Intelligence turned on. Long calls summarize in parts when needed. |
| **Ollama, downloaded** | On your Mac | Free and local with downloaded models. Needs Ollama 0.12.6 or later. |
| **Ollama, hosted** | Ollama's servers | Sends summary details off your Mac under your Ollama account. |
| **OpenAI, Gemini, or Claude** | Provider servers | Opt-in cloud summaries sent straight from your Mac. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |

While EG-M runs, History shows progress stages and falls back to **Highlights** quoted from the transcript if a full summary cannot finish.

If you pick a cloud summary engine, including OpenAI, Gemini, Claude, or a hosted Ollama model, requests go straight from your Mac to that provider. Envious Labs never sees them. That request can include the transcript, your notes, optional **About you** details, and meeting details like start time, recorded length, and call app. When matched to a calendar event, it also sends the event title, scheduled length, and invited people's names or email details. Even if **Your name** is blank, a cloud summary can still include your name from the calendar invite or your macOS account.

## Calendar naming and consent

Calendar naming is optional. Skip it during setup with **Not now**, or toggle **Name meetings from my calendar** under **General**.

When on, EnviousMeet checks for a non-all-day event during the calendar event or up to 10 minutes before it starts or after it ends. It uses that event to name the meeting and list invited attendees. Access is read-only and never starts recording. Because macOS 14+ requires full calendar access to read event titles, macOS asks for full access when you turn this on. Otherwise meetings use the summary title or call app and date.

Recording laws vary by place and often require everyone's agreement first. Before your first recording, EnviousMeet asks you to confirm you will inform people and get consent where required by law.

Take the tour on the [EnviousMeet page](/meetings/) or follow setup in [EnviousMeet: Record a Meeting](/help/enviousmeet-record-a-meeting/).
