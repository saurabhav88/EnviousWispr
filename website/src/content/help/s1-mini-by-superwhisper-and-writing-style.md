---
title: "S1-mini by Superwhisper and Its Writing Style Settings"
description: "S1-mini is the lightest on-device AI Polish option, and its Tone, Structure and Context settings change how your dictation is written."
category: "ai-polish"
section: "Polish"
order: 4
keywords: ["s1-mini", "s1 mini", "superwhisper", "writing style", "tone", "casual", "formal", "lists", "prose", "email", "context", "lightweight", "small model", "8 gb mac", "on-device polish", "bullet points", "too formal", "too casual", "polish skipped on long dictation"]
related: ["choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini", "model-downloads-and-management", "using-ollama-for-fully-offline-ai-polish"]
updated: 2026-12-25
deflection: "can_resolve"
---
S1-mini is a small AI model, made by Superwhisper, that tidies up dictated text. It is the smallest of the built-in downloadable polish models, next to the three EG-1 sizes. It runs entirely on your Mac, it is free, and there is no API key to manage. To use it, open **AI Polish**, make sure **Enable AI Polish** is on, click **Change** and pick **S1-mini**. If a **Download** button appears, click it.

### Should I pick S1-mini or EG-1?

EG-1 stays the recommended choice, and its smallest size, EG-1 Micro, suits a Mac with little room to spare. Pick S1-mini if you dictate in English and want the smallest built-in download.

- **Small download.** S1-mini is a 484 MB download, about a tenth the size of EG-1 and smaller than EG-1 Micro's 805 MB. It needs around 1 GB of free disk space while it installs.
- **English first.** It cleans up other languages without translating them, but it may miss a mid-sentence correction you make in those languages.

### Why was my long dictation not polished?

S1-mini works best on short and medium dictations. When a dictation is longer than S1-mini can polish, the app skips polish for that dictation and gives you the cleaned-up transcription instead. The S1-mini card under **AI Polish** shows how long a dictation it can polish.

### Make the text more casual or more formal

In **AI Polish**, with **S1-mini** selected, set **Tone**. A change applies to your next dictation.

- **Casual** and **Semi-casual** write the way you would text.
- **Semi-formal** keeps capitals and full stops. This is the default.
- **Formal** keeps capitals and full stops and is the most formal of the four.

### Turn a spoken list into bullet points, or stop it

Set **Structure** in the same S1-mini settings.

- **Lists** turns "apples, oranges, bananas" into bullet points when you speak a run of items. Ordinary sentences are left alone. This is the default.
- **Prose** keeps everything as sentences.

### Get a greeting and sign-off laid out for an email

Set **Context** in the same S1-mini settings.

- **General** is the default and changes nothing about layout.
- **Email** lays out a greeting line and a sign-off block when you dictate them. It is intended to format the greeting and sign-off you dictated, rather than invent them. Like any AI polish, it can still make a mistake, so check the result before sending it.

Every writing style setting starts on its default. If you leave them unchanged, S1-mini uses **Semi-formal**, **Lists**, and **General**.

| Setting | Options | Default |
| --- | --- | --- |
| **Tone** | **Casual**, **Semi-casual**, **Semi-formal**, **Formal** | **Semi-formal** |
| **Structure** | **Lists**, **Prose** | **Lists** |
| **Context** | **General**, **Email** | **General** |

### Use S1-mini through Ollama

If you pulled S1-mini into Ollama yourself as `hf.co/superwhisper/s1-mini-GGUF` (with any tag) and selected it there, EnviousWispr recognises it and sends it the same instructions it sends the built-in copy. A copy saved under another name is treated like any other Ollama model. While Ollama is running, the same **Tone**, **Structure** and **Context** settings appear in **AI Polish** when you select that model in **Ollama**. For Ollama setup, see [Using Ollama for Fully Offline AI Polish](/help/using-ollama-for-fully-offline-ai-polish/).

### Where does the S1-mini name and licence appear?

S1-mini is licensed under Apache-2.0 with a term requiring the exact name and credit 'S1-mini by Superwhisper'. You can read the licence and notices inside the app under **App Settings** > **Licenses** > **View notices**.
