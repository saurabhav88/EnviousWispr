---
title: "Dictate First Drafts That Sound Like You"
description: "Keep your own phrasing and rhythm by picking the right cleanup level in EnviousWispr on Mac."
topic: writing-productivity
pubDate: 2026-03-14
updatedDate: 2026-12-19
tags: ["writing", "dictation", "workflow", "writing-style"]
draft: false
author: "Saurabh Vaish"
---

Dictation loses its appeal fast when the words on screen read like a stiff corporate memo instead of something you would write. The problem is rarely speech recognition accuracy. Most often, an overly aggressive rewrite step sands down your sentence rhythm, swaps out casual phrasing, and turns crisp fragments into polite filler.

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs running macOS 14 Sonoma or later, with a separate free app for Android. Instead of forcing one heavy rewrite style on every sentence, EnviousWispr separates local transcription from cleanup and lets you pick the level of polish that fits your writing voice.

## Why dictated drafts sometimes sound generic

Speech models transcribe what you literally said, complete with false starts, "um" and "like," and conversational pacing. Most writers want those verbal stumbles removed without losing contractions, sharp turns of phrase, or short sentences used for emphasis.

When a post-processing model tries to make text sound "more formal," it flattens those personal rhythms. The fix is picking the right level of cleanup under **AI Polish** in EnviousWispr and treating the pasted output as raw clay for your final edit.

## Five polish levels in EnviousWispr, compared

Every speech engine in EnviousWispr (**Fast** via Parakeet Ultra for 25 European languages, and **All Languages** via Whisper Large v3 Turbo for 99+ languages) runs locally on your Mac. From there, pick your cleanup mode under **AI Polish**.

### 1. Deterministic cleanup only (no AI model)

Switch **Enable AI Polish** off when you want zero AI rewriting. EnviousWispr still applies custom spellings from **Dictionary**, formats numbers and dates, converts spoken emoji if switched on, and removes filler words when enabled under **Dictation Settings > Engine**. Your word order and sentence fragments stay untouched.

### 2. EG-1 in three sizes (on-Mac, free)

EG-1 is our own free, on-device model built for dictation on macOS 14 or later (Apple Silicon). It clears lingering fillers, fixes punctuation, and resolves mid-sentence self-corrections while preserving your tone. **AI Polish** marks the right fit as **Best for this Mac**:

- **EG-1 (4.7 GB, 5.5 GB peak memory):** Highest accuracy (97% English, 86% International in our tests), built for long drafts and non-English writing.
- **EG-1 Mini (2.1 GB, 2.9 GB peak memory):** Balanced option (96% English, 82% International) using roughly half the memory.
- **EG-1 Micro (805 MB, 1.6 GB peak memory):** Lightest size (92% English, 71% International) for short English takes on 8 GB Macs.

### 3. S1-mini (on-Mac, 484 MB)

S1-mini is the smallest built-in on-device download (about 484 MB, macOS 14+). It adds a **Writing style** card with **Tone** (Casual, Semi-casual, Semi-formal, Formal), **Structure** (Lists or Prose), and **Context** (General or Email). Writers often choose **Casual** or **Semi-casual** with **Prose** so in-paragraph examples stay as sentences.

### 4. Apple Intelligence (macOS 26 or later)

On supported Macs running macOS 26 or later with Apple Intelligence turned on in System Settings, Apple's built-in on-device model handles filler removal, punctuation, paragraphs, and counted lists locally. Below macOS 26, it falls back cleanly to deterministic cleanup, so pick EG-1 or S1-mini on macOS 14 or 15.

### 5. Ollama and cloud keys (OpenAI, Gemini, Claude)

Under **Your own setup**, **Ollama** distinguishes models downloaded to your Mac (free, offline, text stays local) from Ollama hosted models (sent to Ollama's servers, needing sign-in and sometimes a paid plan). Under **Cloud**, add your own API key for **OpenAI**, **Gemini**, or **Claude**. Requests go straight from your Mac to that provider, never through Envious Labs. OpenAI and Gemini requests ask the provider not to retain history (`"store": false`, governed by provider terms); Claude uses your key without that flag. Across every choice, audio stays on your Mac.

Read [Choosing an AI Provider](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/) and [What Is AI Polish?](/help/what-is-ai-polish/) for the full breakdown.

## What keeping your voice looks like

Here is a short blog opening spoken out loud and cleaned up locally:

**What you say:**
> okay so I want to start this piece by talking about how most productivity advice is written by people who have never had a real creative block they say write every day and do morning pages but that misses the point when the problem is not discipline it is being scared of writing something bad

**What gets pasted:**
> Most productivity advice is written by people who have never had a real creative block. "Write every day" and "do morning pages" sound reasonable, yet they miss the point when the problem is not discipline. It is being scared of writing something bad.

The filler words are gone, the punctuation works, and the blunt final sentence keeps its punch.

## Three quick checks before you edit

1. **Test two options on the same paragraph.** Read one short passage with **Enable AI Polish** off, then try **EG-1** and **S1-mini** (set to Casual or Semi-casual) to see which leaves your sentence rhythm alone.
2. **Teach it your names and phrases.** If the speech engine mishears a character name or specialized term, fix it once in the pasted text so the **Self-Learning Dictionary** adds it locally for next time.
3. **Keep human editing as the last step.** Treat any polish output as a clean first draft, and read it against the tone you intended before publishing.

If you have not tried dictating drafts yet, read [Dictation for Writers: Skip the Blank Page](/blog/dictation-for-writers-skip-blank-page/) or [download EnviousWispr free](/#download) to test which polish level sounds most like you.
