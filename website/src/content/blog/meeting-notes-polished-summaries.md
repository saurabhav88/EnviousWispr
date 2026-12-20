---
title: "Meeting Notes and Summaries on Mac Without a Bot"
description: "Capture quick post-meeting voice recaps right after a call, or record full calls locally with EnviousMeet on your Mac."
topic: writing-productivity
pubDate: 2026-03-13
updatedDate: 2026-12-19
tags: ["meetings", "enviousmeet", "dictation", "productivity"]
draft: false
author: "Saurabh Vaish"
---

The clearest window for meeting notes is the minute right after a call ends, before the next browser tab steals your attention. Typing decisions, owners, and deadlines from scratch takes ten minutes, so follow-ups keep sliding to the end of the day.

EnviousWispr is a free, open-source Mac dictation app for Apple Silicon Macs on macOS 14 or later, paired with a separate free app for Android. It gives you two ways to leave meetings with clear notes: a quick spoken debrief right after any conversation, or full call recording inside [EnviousMeet](/meetings/). EnviousMeet is the free, open-source meeting recorder built into EnviousWispr for Mac: no bot joins your call, audio stays on your Mac, and transcripts are written locally. Summaries stay on your Mac too unless you pick a cloud summary engine.

## Path 1: A quick post-meeting voice debrief

For hallway chats, informal 1:1s, or fast Slack follow-ups, speaking a quick summary beats opening a blank doc. Hold your keybind, talk through what was decided, and let go.

**What you say:**
> met with product and sales about the Q3 launch timeline decisions Sarah confirmed the beta ships May 15 and we agreed to cut the enterprise tier from the first launch and revisit in Q4 action items Mark owns the partner outreach deck due Friday and I need to send the updated roadmap to the board by Thursday open question nobody owns the pricing page copy yet

**What lands in your notes app:**
> **Q3 Launch Timeline**
>
> **Decisions:**
> - Beta ships May 15 (confirmed by Sarah)
> - Enterprise tier cut from the first launch; revisit in Q4
>
> **Action items:**
> - Mark: partner outreach deck, due Friday
> - Me: send updated roadmap to the board, due Thursday
>
> **Open question:**
> - Pricing page copy has no owner yet

Saying cue words like "decisions," "action items," and "open question" helps **AI Polish** group notes cleanly. Speech recognition always stays on your Mac, and audio never leaves it.

Under **AI Polish**, you keep text on your Mac with EG-1, S1-mini (set **Structure** to **Lists**), or an Ollama model you downloaded. Apple Intelligence stays local too on macOS 26 or later when available and enabled; earlier macOS versions run deterministic cleanup instead. Cloud options work separately. Hosted Ollama models require Ollama sign-in and may need a paid plan, while OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. Any cloud option receives your selected text, cleanup instructions, applicable custom words, and the destination app name.

## Path 2: Record and summarize full calls with EnviousMeet

When a quick debrief is not enough and you want exact quotes or multi-speaker action items, open [EnviousMeet](/meetings/). EnviousMeet (in Beta, on Mac) is the free, open-source meeting recorder built inside EnviousWispr for Mac. No bot joins your call, your audio stays on your Mac, and the transcript is written locally on your Mac. The one exception is choosing a cloud summary engine.

Here is how EnviousMeet handles a call:

- **Microphone and call sound:** Records your microphone and, on macOS 14.2 or later, the call sound across Zoom, Microsoft Teams, Google Meet, and in-person rooms. Optional Calendar permission names meetings from your calendar event and saves who was invited.
- **Mute-following:** Works in the **Zoom app**, **Microsoft Teams app**, and **Google Meet in Chrome or Safari** when **Leave my voice out when I'm muted** is enabled on the **General** tab (on by default) and **Accessibility** permission is granted. EnviousMeet leaves your microphone out once it confirms you're muted. A few seconds around a mute change may still be recorded. If EnviousMeet cannot confirm your mute button, it keeps recording your microphone.
- **Live words and speaker labels:** Watch live words during the call via Apple (macOS 26+, per-language downloads) or Universal (99 languages, excluding Cantonese), and drop markers with **Mark moment** or **Action item**. After the call, when call sound contains speech, the local transcript labels your microphone **You** and callers as numbered speakers or supported names when EnviousMeet has enough evidence; when call sound contains no speech, separable voices get numbered labels. While meeting audio stays in **History** (until deleted or per **App Settings > Recordings**), you can play it back or export an M4A file.

### Where meeting summaries run

Under **EnviousMeet > Summaries**, summary engines are separate from dictation's **AI Polish**.

| Summary engine | Where text goes | Notes |
|---|---|---|
| **EG-M** | Stays on your Mac | Our summary model built on Gemma 4 12B (Apache 2.0). Needs 16 GB+ Mac memory; runs in a separate helper so EG-1 and S1-mini dictation polish keep running. |
| **Apple Intelligence** | Stays on your Mac | Needs macOS 26 or later with Apple Intelligence available and enabled. Long meetings may be summarized in parts. |
| **Ollama (downloaded)** | Stays on your Mac | Free models you downloaded locally (requires Ollama 0.12.6+). |
| **Ollama (hosted)** | Ollama's servers | Needs Ollama sign-in and may need a paid plan (requires Ollama 0.12.6+). |
| **OpenAI, Gemini, or Claude** | That provider | Separate cloud providers, straight from your Mac. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |

When you pick a cloud summary engine (OpenAI, Gemini, Claude, or a hosted Ollama model), EnviousMeet sends your transcript, typed notes, optional **About you** details, and meeting details straight to that provider. Meeting details include calendar details when available, plus your name from a matched calendar invite or macOS account if **Your name** is blank. Audio stays on your Mac.

Before recording any call or room conversation, tell participants and get consent where local law requires it. Read the full walkthrough in [EnviousMeet: Record a Meeting](/help/enviousmeet-record-a-meeting/).

## Pick the habit that fits the meeting

Keep the quick spoken debrief for informal check-ins and personal reminders, and use EnviousMeet when exact quotes, multi-speaker action items, or client commitments matter. To share recaps right after a call, read [Why Async Slack Updates Get Clearer When You Speak](/blog/async-communication-better-when-you-speak/) or [download EnviousWispr free](/#download).
