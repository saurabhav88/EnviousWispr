---
title: "Dictate First Drafts That Sound Like You"
description: "Keep your own phrasing and rhythm by picking the right cleanup level in EnviousWispr on Mac."
topic: writing-productivity
pubDate: 2026-03-14
updatedDate: 2026-12-25
tags: ["writing", "dictation", "workflow", "writing-style"]
draft: false
author: "Saurabh Vaish"
---

Dictation loses its appeal fast when the words on screen read like a stiff corporate memo instead of something you'd actually say. Usually the speech recognition got the words right, and an overly eager rewrite step smoothed out your contractions, swapped casual phrasing for formal filler, and flattened your shorter sentences.

EnviousWispr is an Apple Silicon Mac dictation app, free and open source for macOS 14 or later, that keeps speech recognition on your computer and lets you choose how lightly or thoroughly your draft gets cleaned up afterward.

## Why keeping your cadence matters

When you talk out loud, your sentences naturally vary in length. You use contractions, short punchy lines for emphasis, and conversational phrasing that feels direct to read. Most writers want the "um" and false starts cleared away while keeping those habits intact.

Look at the difference on the same spoken column lead from Marcus Weber:

**What Marcus says aloud:**
> okay so I want to open this column by talking about why open offices never really died um people blame the floor plan but the real problem is nobody wants to be the person who looks unreachable on a Tuesday afternoon

**Over-smoothed rewrite (what you don't want):**
> In this column, I would like to examine why open-plan offices have persisted. While individuals frequently attribute this to architectural layout, the underlying challenge stems from workplace norms regarding availability.

**With Enable AI Polish off or light EG-1 cleanup:**
> I want to open this column by talking about why open offices never really died. People blame the floor plan, but the real problem is nobody wants to be the person who looks unreachable on a Tuesday afternoon.

The spoken version keeps the contractions, the conversational rhythm, and the bite at the end.

## Picking the cleanup level that fits your voice

Transcription and rewriting are two separate steps in EnviousWispr. All four speech models (**Parakeet Ultra**, **Cohere Large**, **Cohere Small**, and **Whisper**) transcribe your audio locally on your Mac ([Choosing a Speech Engine](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/)). Afterward, you decide how **AI Polish** handles the text:

- **Zero AI rewriting:** Switch **Enable AI Polish** off at the top of **AI Polish**. EnviousWispr still applies your custom spellings (**Dictionary > Your Words**), **Snippets**, number and date formatting, and the **Remove filler words** or **Spoken emoji** toggles (both under **Dictation Settings > Engine**) without touching your sentence structure.
- **Voice-friendly polish on your Mac with EG-1:** **EG-1**, **EG-1 Mini**, and **EG-1 Micro** are our own free on-device dictation cleanup models (distributed under the EG-1 Community Model License) built for macOS 14 or later. **AI Polish** highlights one of the three sizes as **Best for this Mac**, cleaning up filler and punctuation while keeping your phrasing intact, with scores of **96.8%** (**EG-1**), **95.6%** (**EG-1 Mini**), and **92.4%** (**EG-1 Micro**) across 1,462 English dictations in our [public cleanup benchmarks](/benchmarks/). **S1-mini** (484 MB, macOS 14 or later) adds **Tone** (**Casual** or **Semi-casual** work well for essays), **Structure**, and **Context** controls. Watch out for two quirks in **S1-mini**: **Structure** defaults to **Lists**, so switch it to **Prose** unless you want bullet points, and it skips polish on dictations longer than its card limit, falling back to basic cleanup.
- **Built-in Mac option:** **Apple Intelligence** runs locally on supported Macs on macOS 26 or later when turned on (**System Settings > Apple Intelligence & Siri** on macOS 26, or check status on the **AI Polish** page on macOS 27+). Earlier macOS versions skip it silently and return pre-AI cleaned text.
- **Your own model or cloud provider:** **Ollama** splits downloaded models (free, text stays on your Mac) from hosted models (**Runs on Ollama's servers**, needs Ollama sign-in and may need a paid plan). Cloud choices (**OpenAI** with an eligible ChatGPT Plus or Pro plan or API key, **Gemini** with an API key, and **Claude** with an API key) send your dictated text and cleanup context straight from your Mac to that provider.

See [Choosing an AI Provider](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/), [What Is AI Polish?](/help/what-is-ai-polish/), [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/), and [Privacy Overview](/help/privacy-overview/) to compare options in detail.

## Three quick habits that protect your voice

1. **Test one paragraph back-to-back.** Dictate the same four sentences with **Enable AI Polish** off, then with **EG-1**, and then with **S1-mini** set to **Casual** and **Prose**. Hearing the difference takes two minutes and saves you from rewriting a whole chapter later.
2. **Teach it your recurring terms once.** If a proper noun or signature phrase comes out wrong, fix it directly inside the pasted text. On supported fields, EnviousWispr can learn that spelling on your Mac for next time, with a quick **Undo** pill if you want to skip it. See [Self-Learning Dictionary](/help/self-learning-dictionary/).
3. **Skim for flattened contractions before publishing.** Give important drafts a human read, paying attention to spots where an AI pass may have turned "won't" into "will not" or smoothed out a sharp transition. See [Hallucination Protection](/help/hallucination-protection/) for how built-in checks catch obvious errors.

Ready to pair voice-first drafting with a full blank-page routine? Read [Dictation for Writers: Skip the Blank Page on Mac](/blog/dictation-for-writers-skip-blank-page/) or [download EnviousWispr free](/#download).
