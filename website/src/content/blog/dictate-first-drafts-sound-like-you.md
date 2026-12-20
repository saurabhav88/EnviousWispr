---
title: "Dictate First Drafts That Sound Like You"
description: "Keep your own phrasing and rhythm by picking the right cleanup level in EnviousWispr on Mac."
topic: writing-productivity
pubDate: 2026-03-14
updatedDate: 2026-12-20
tags: ["writing", "dictation", "workflow", "writing-style"]
draft: false
author: "Saurabh Vaish"
---

Dictation loses its appeal fast when the words on screen read like a stiff memo instead of something you wrote. The culprit is rarely speech recognition accuracy. More often, an eager rewrite step sands down your rhythm, swaps casual phrasing for formal filler, and turns short punchy lines into polite fluff.

EnviousWispr is a free, open-source Mac dictation app for Apple Silicon Macs on macOS 14 or later, with a separate free app for Android. It keeps speech recognition on your Mac and lets you pick how lightly or thoroughly your text is cleaned up afterward.

## Why dictated drafts sometimes sound generic

Speech models write down what you literally said, complete with false starts, "um" and "like," and conversational pacing. Most writers want those verbal stumbles cleared out without losing contractions, sharp turns of phrase, or short sentences used for emphasis.

When an AI step tries to smooth everything into corporate prose, those personal habits disappear. The fix is picking the right level under **AI Polish**, then doing a quick read-through yourself before publishing.

## How the cleanup choices compare

All four speech models run locally on your Mac: Parakeet Ultra (25 European languages), Cohere Large or Cohere Small (14 languages) and Whisper Large v3 Turbo (99+ languages). Under **AI Polish**, you can keep text on your Mac or send it to a cloud provider:

| Option | Where text goes | Best for |
|---|---|---|
| **Enable AI Polish** off | Stays on your Mac | Skipping AI rewrites while deterministic cleanup still runs. |
| **EG-1** (three sizes) | Stays on your Mac | Balanced cleanup, punctuation, and mid-sentence self-corrections. |
| **S1-mini** (484 MB) | Stays on your Mac | Writers who want **Tone**, **Structure**, and **Context** controls. |
| **Apple Intelligence** | Stays on your Mac | Built-in cleanup, paragraphs, and counted lists on macOS 26+. |
| **Ollama (downloaded)** | Stays on your Mac | Free local models you download into Ollama. |
| **Ollama (hosted)** | Ollama's servers | Hosted models on Ollama's servers (needs sign-in; may need paid plan). |
| **OpenAI, Gemini, or Claude** | That provider | Cloud polish, straight from your Mac. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |

### Deterministic cleanup only

Turn **Enable AI Polish** off to skip AI rewriting. EnviousWispr still runs enabled deterministic steps: custom spellings, **Snippets**, number and date formatting, spoken emoji, and filler removal under **Dictation Settings > Engine**. No AI rewords your sentences, though recognition and those enabled steps still shape the text.

### EG-1 and S1-mini (on-Mac, free)

EG-1 is our own free, on-device model built for macOS 14 or later. It clears lingering fillers, fixes punctuation, and cleans up mid-sentence self-corrections while aiming to keep your tone. **AI Polish** marks one card **Best for this Mac**:

- **EG-1 (4.7 GB, 5.5 GB peak memory):** 97% English and 86% International in our tests, for long drafts and non-English writing.
- **EG-1 Mini (2.1 GB, 2.9 GB peak memory):** 96% English and 82% International using roughly half the memory.
- **EG-1 Micro (805 MB, 1.6 GB peak memory):** 92% English and 71% International for short English takes on smaller Macs.

S1-mini (484 MB, macOS 14 or later) adds a **Writing style** card for **Tone** (Casual, Semi-casual, Semi-formal, Formal), **Structure** (Lists or Prose), and **Context** (General or Email). Writers who want relaxed prose often pick **Casual** or **Semi-casual** with **Prose**.

### Apple Intelligence (macOS 26 or later)

Apple's model runs locally on supported Macs on macOS 26 or later when Apple Intelligence is available and enabled. On macOS 26, switch it on in **System Settings > Apple Intelligence & Siri**. On macOS 27 or later, check its status on EnviousWispr's **AI Polish** page. Older macOS versions skip it silently and return deterministic cleanup instead, so pick EG-1 or S1-mini on macOS 14 or 15.

### Ollama and API-key cloud providers

Under **Your own setup**, **Ollama** separates downloaded models (free, on your Mac) from hosted models (Ollama's servers, needs Ollama sign-in, may need a paid plan). Under **Cloud**, add your own API key for OpenAI, Gemini, or Claude. Any cloud option sends selected text, cleanup instructions, applicable custom words, and the destination app name straight to that provider. For OpenAI and Gemini, EnviousWispr asks the provider not to retain the request, though provider policy governs retention; EnviousWispr does not send that flag to Claude. Audio stays on your Mac on every option. See [Choosing an AI Provider](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/) and [What Is AI Polish?](/help/what-is-ai-polish/).

## What keeping your voice looks like

Here is an example of how a spoken blog opening can clean up while keeping its bite.

**What you say:**
> okay so I want to start this piece by talking about how most productivity advice is written by people who have never had a real creative block they say write every day and do morning pages but that misses the point when the problem is not discipline it is being scared of writing something bad

**What you want on the page:**
> Most productivity advice is written by people who have never had a real creative block. "Write every day" and "do morning pages" sound reasonable, yet they miss the point when the problem is not discipline. It is being scared of writing something bad.

The fillers vanish, the punctuation lands cleanly, and the short last sentence keeps its punch.

## Three habits before you edit

1. **Test two options on one paragraph.** Dictate the same lines with **Enable AI Polish** off, then try EG-1 or S1-mini to see which sounds closest to you.
2. **Teach it your recurring terms.** Fix a misheard name inside the text EnviousWispr pasted. On supported fields with Accessibility permission granted, EnviousWispr watches edits for up to 60 seconds after automatic paste. When **Learn new words** is ready, a local check decides whether to save it, showing **Added to dictionary** or **Updated in dictionary** with a 12-second **Undo** option if saved, and another local check applies learned fixes when **Enable Dictionary** and **Fix words it learned** are on. See [Self-Learning Dictionary](/help/self-learning-dictionary/).
3. **Give every draft a human read.** AI Polish is built to respect your meaning and checks for obvious mistakes, yet AI can still get things wrong. Read anything important before you publish.

Ready to pair voice with a fuller writing routine? Read [Dictation for Writers: Skip the Blank Page on Mac](/blog/dictation-for-writers-skip-blank-page/) or [download EnviousWispr free](/#download).
