---
title: "EnviousMeet: Free, Private Meeting Notes With No Bot"
description: "Record calls and in-person meetings on your Mac with no bot joining. Audio stays on your Mac and transcripts are written locally; optional cloud summaries send meeting text and details to your chosen provider."
topic: getting-started
pubDate: 2026-12-19
updatedDate: 2026-12-27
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
    answer: "EG-M runs on your Mac and needs 16 GB or more of memory. On smaller Macs, you can run Apple Intelligence on macOS 26+, a downloaded Ollama 0.12.6+ model, or an opt-in cloud summary engine using your own account."
  - question: "Does EnviousMeet follow my mute button?"
    answer: "Yes, when it can confirm you are muted. With Accessibility permission on, it leaves your microphone out while the Zoom app, Microsoft Teams app, or Google Meet in Chrome or Safari shows you muted. If it cannot read your mute button, it keeps recording your voice."
  - question: "How does EnviousMeet label speakers in a meeting?"
    answer: "During a call with live words, call sound, and the Speaker labels download ready, your microphone shows as You and callers move into Speaker 1, Speaker 2, or supported app names. Finished transcripts label callers with numbered labels, supported names, or Call whenever callers' voices cannot be separated."
  - question: "Do I need consent before recording a meeting?"
    answer: "Yes. Recording laws vary by place, and many jurisdictions require everyone on a call or in a room to agree before you record. You are responsible for telling people and getting consent where the law requires it."
---

Waiting for a recording bot to sit in the meeting lobby gets old fast, and paying monthly per-seat fees to keep notes from your own calls is worse.

That's why **EnviousMeet** (tagged **Beta** in the sidebar) lives right inside EnviousWispr for Mac. It brings free, open-source (GPLv3) meeting notes to the dictation app you already use: no bot joins your call, audio stays on your Mac, and transcripts are written locally. Summaries are written on your Mac too unless you pick a cloud summary engine. EnviousMeet runs on Mac only, though there's a separate free [Android app](/android/) for phone dictation with **EG-1 Micro**, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** right beside your existing keyboard.

| At a glance | Details |
|---|---|
| License | Free and open source under GPLv3 |
| Mac support | Apple Silicon M1 or later on macOS 14 Sonoma or later |
| Call sound and prompts | Requires macOS 14.2 or later (below 14.2, mic only) |
| Phone companion | Separate free [Android dictation app](/android/) (**EG-1 Micro**, **Cohere Small**, **Self-Learning Dictionary**, **Snippets**, keep your own keyboard; [Android comparison](/compare/best-offline-voice-to-text-android/)); EnviousMeet runs on Mac only |

## Recording calls without a bot in the room

Because EnviousMeet captures sound directly on your Mac instead of dialing in, nobody sees an extra guest enter a Zoom or Google Voice sync:

- **Microphone and call sound:** On macOS 14.2 or later, EnviousMeet records your mic and your Mac's call sound together, including over AirPods, without recording your screen. For in-person meetings, open the menu bar and choose **Start Meeting Recording**, or click **History > Meetings > Record a meeting**.
- **Optional call offers:** Under **EnviousMeet > General > When a call starts**, choose **Ask**, **Start by itself**, or **Off**. Call detection needs macOS 14.2+, completed EnviousMeet setup, and Accessibility permission. It recognizes Zoom, Teams, FaceTime, Webex, Slack, browser meetings like Google Meet (keep the meeting in the active tab of the front window when it starts), and 22 browser calling services like Google Voice. Those browser calling services always ask before recording, even if you pick **Start by itself**. Start listen-only webinars manually from the menu bar ([When a Call Starts](/help/enviousmeet-when-a-call-starts/)).

## Who said what, even when you hit mute

Say you're in a weekly product sync on a 16 GB+ Mac with **Leave my voice out when I'm muted** on:

- **Follows your mute button:** Enabled by default under **EnviousMeet > General** (needs Accessibility permission), mute-following supports the **Zoom app**, **Microsoft Teams app**, and **Google Meet in Chrome or Safari**. While it confirms you're muted, your mic stays out of the recording, live words, transcript, and summary while callers keep recording. It never mutes you in the call, a few seconds around a toggle can carry over, and if it can't read your mute button it keeps recording your mic so nothing is missed.
- **Live words:** Under **EnviousMeet > Transcription**, pick **Apple** (macOS 26+ on-Mac recognition with per-language downloads) or **Universal** (one download for any supported Mac covering 99 languages, excluding Cantonese).
- **Live vs finished speaker labels:** With live words, call sound, and the **Speaker labels** download ready, your mic appears as **You** while live call speech starts under **Speaker** and moves into **Speaker 1** or supported app names (Zoom app, Teams app, Google Meet, and Teams and Zoom on the web) when there's enough evidence.
- **Full local transcript:** Once you hang up, your chosen model under **EnviousMeet > Transcription** writes the full transcript on your Mac, falling back to another ready model if yours is missing or doesn't know the language. Parakeet Ultra covers 25 European languages, Cohere Large and Cohere Small cover 14, and Whisper covers 99+ languages. ([Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).) When call sound has speech, your mic is labeled **You** and callers get numbered labels, supported names, or **Call**; for in-person meetings with no call sound, separable voices get numbered labels.

## Notes, playback, and re-running a transcript

Open any finished call under **History > Meetings** to read the transcript beside **Your notes**. During the call, **Mark moment** drops a timed marker and **Action item** flags a note as a task.

EnviousWispr keeps a smaller local audio copy for the retention period you pick under **App Settings > Recordings**. While that recording stays on your Mac, open the `···` menu to choose **Save audio…** (export one M4A file), **Transcribe again with** (re-run another local speech model), or **Delete recording, keep text**.

## Send notes to Obsidian, Notion or Apple Notes

Set up an app under **EnviousMeet > Note Apps**, then open a meeting's **···** menu, choose **Send to** your app, and click **Send**. Pick what to send: the AI summary, your notes, and the full transcript. With calendar access and your approval for each client, new client meetings can send automatically when EnviousMeet can confirm who was on the call. An **Everyone else** switch covers other meetings, including client meetings it cannot confirm, while interviews always wait for your click. The note goes straight from your Mac and Envious Labs never receives it, though Notion stores it on its servers and synced vaults or iCloud Notes sync as usual ([setup steps](/help/enviousmeet-record-a-meeting/#send-notes-to-obsidian-notion-or-apple-notes)).

## Local summaries with EG-M, or your own cloud key

Summary engines live under **EnviousMeet > Summaries**, separate from dictation's **AI Polish**:

| Summary engine | Where it runs | What to know |
|---|---|---|
| **EG-M** | On your Mac | Built on Gemma 4 12B base weights under Apache 2.0 with the Envious Labs EG-M LoRA adapter. Needs 16 GB+ memory and runs in its own helper, so **EG-1** and **S1-mini** dictation polish keep running. History shows progress stages and falls back to **Highlights** quoted from the transcript if a full summary can't finish. |
| **Apple Intelligence** | On your Mac | Free on macOS 26+ when turned on in System Settings; long calls summarize in parts when needed. |
| **Ollama (downloaded)** | On your Mac | Free and local with downloaded models; needs Ollama 0.12.6 or later. |
| **Ollama (hosted)** | Ollama's servers | Sends the meeting transcript, your notes, and meeting details off your Mac under your Ollama sign-in to write the summary; also needs Ollama 0.12.6 or later and may need a paid plan. |
| **OpenAI, Gemini, or Claude** | Provider servers | Opt-in cloud summaries straight from your Mac. OpenAI works with an eligible ChatGPT Plus or Pro sign-in (no API key needed; counts toward ChatGPT usage) or your own API key; Gemini and Claude use your API key, and all three require a chosen model ([ChatGPT plan guide](/help/using-your-chatgpt-plan-for-ai-polish/)). |

If you choose a cloud summary engine, audio still stays on your Mac, and requests go straight from your Mac to that provider, never through Envious Labs. Each cloud request can send the transcript, your notes, optional **About you** details, start time, recorded length, call app, and (when matched to a calendar event) the event title, scheduled length, and invited people's names or email details; if **Your name** is blank, it can still include your name from the calendar invite or your macOS account. See [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) and [Privacy Overview](/help/privacy-overview/) for the full data and telemetry breakdown.

## Optional calendar names and consent

Calendar naming is optional: skip it during setup with **Not now**, or toggle **Name meetings from my calendar** under **EnviousMeet > General**. When on, EnviousMeet checks at the time the meeting starts for a non-all-day event within 10 minutes before it starts or after it ends, then uses that title and saves who was invited. Access is read-only and never starts recording; macOS 14+ requires full calendar access to read titles, and without it meetings use the summary title or call app and date.

Recording laws vary by place and often require everyone's agreement first. Before your first recording, EnviousMeet asks you to confirm you'll tell people and get consent where required by law.

Take the tour on the [EnviousMeet page](/meetings/) or walk through setup in [EnviousMeet: Record a Meeting](/help/enviousmeet-record-a-meeting/).
