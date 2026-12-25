---
title: "Choosing an AI Provider"
description: "The AI Polish options, what each one costs, and which ones keep your text on your Mac."
category: "ai-polish"
section: "Polish"
order: 2
keywords: ["turn off ai", "turn ai off", "disable ai", "no ai", "none", "provider", "openai", "chatgpt", "gemini", "claude", "apple intelligence", "ollama", "s1-mini", "superwhisper", "eg-1", "which ai", "api key", "faster polish", "fast mode", "speed up polish", "change provider", "stop rewriting my words"]
related: ["using-your-chatgpt-plan-for-ai-polish", "ai-polish-and-cloud-data", "api-key-security", "s1-mini-by-superwhisper-and-writing-style"]
updated: 2026-12-25
deflection: "can_resolve"
---
AI Polish tidies up your dictation after transcription, and you choose which provider does the work. Your audio stays on your Mac on every option. Open **AI Polish** to choose.

### Which AI Polish option should I pick?

- **macOS 26 or later, on a Mac that supports Apple Intelligence:** Apple Intelligence is a free option built into macOS. The on-device model must be available. Check its status in **AI Polish**. Read [Apple Intelligence Setup](/help/apple-intelligence-setup/) for the steps for your macOS version.
- **macOS 14 or 15, or a Mac that does not support Apple Intelligence:** choose EG-1. Apple Intelligence polish needs macOS 26, so on an older macOS the AI step is skipped and you get the cleaned-up text without AI polish.
- **A Mac with little free space or memory:** choose EG-1 Micro, the smallest EG-1 size, or S1-mini, the smallest built-in download.

### How do I turn AI Polish off?

Turn off **Enable AI Polish** at the top of **AI Polish**. There is no separate "None" option. With the switch off, no AI step runs. You still get filler-word removal and your custom words.

### Which options keep my text on my Mac?

- **Apple Intelligence.** Free. The on-device model must be available. Check its status in **AI Polish**, or read [Apple Intelligence Setup](/help/apple-intelligence-setup/). It needs macOS 26 or later on a Mac that supports Apple Intelligence.
- **EG-1.** Envious Labs' own family of on-device cleanup models tuned for dictation, marked **Recommended** on the AI Polish page. They are free under the EG-1 Community Model License and come in three sizes: **EG-1** (4.7 GB), **EG-1 Mini** (2.1 GB), and **EG-1 Micro** (805 MB). In our December 2026 public test across 1,462 English dictations, EG-1 scored 96.8%, EG-1 Mini 95.6%, and EG-1 Micro 92.4% ([cleanup benchmarks](/benchmarks/)). Download the size you want from the AI Polish page; one size is marked **Best for this Mac**, and the cards show how much memory each size needs and warn when one may strain your Mac.
- **S1-mini.** A small model made by Superwhisper, and the smallest built-in on-device download. It is free. Download it from the AI Polish page. It takes about 484 MB and has three writing style settings. See [S1-mini by Superwhisper and Its Writing Style Settings](/help/s1-mini-by-superwhisper-and-writing-style/).

### How do I use Ollama?

Ollama is a free app that runs AI models on your Mac. You install it yourself, then pick a model in EnviousWispr under **Your own setup**. Models you download to your Mac are free and keep your text on the machine. Ollama also offers hosted models that run on its own servers. EnviousWispr lists them separately and never picks one for you. A hosted model needs you signed in to Ollama, and some need a paid Ollama plan.

### Which options send my text to a company?

OpenAI, Google Gemini, Claude, and hosted Ollama models receive your transcribed text. Your audio stays on your Mac.

- **OpenAI** works with your ChatGPT Plus or Pro plan, so you need no API key. Read [Using Your ChatGPT Plan for AI Polish](/help/using-your-chatgpt-plan-for-ai-polish/). It also works with an OpenAI API key.
- **Google Gemini and Claude** need an account and an API key from that company.
- **Hosted Ollama models** appear under **Runs on Ollama's servers** in Ollama's model list and use your Ollama sign-in.

An API key is a private password that lets EnviousWispr use your account. With a key, you pay the company directly for what you use.

With OpenAI and Gemini, EnviousWispr also asks them not to keep a copy of your request. For the full list of what is sent, read [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).

### What does Faster polish do?

**Faster polish** is a switch for dictation on the OpenAI and Claude cards, for people who use an API key. It asks OpenAI or Anthropic to put your cleanup in its fast lane, and the company charges twice its usual price when it serves the request that way. When the fast lane is busy or slow, EnviousWispr polishes at normal speed instead.

The switch is off until you turn it on, and only some models have a fast lane. In the model menu, those models are marked **Fast mode**. With any other model, the switch is greyed out and says **This model has no fast mode.** This option is not available with a ChatGPT plan, and the switch does not apply to files or meeting summaries.

### How do the AI Polish options compare?

| Option | Where your text goes | Cost | Needs |
|---|---|---|---|
| Apple Intelligence | Stays on your Mac | Free | macOS 26 or later |
| EG-1 | Stays on your Mac | Free | Three sizes, an 805 MB to 4.7 GB download |
| S1-mini | Stays on your Mac | Free | A 484 MB download |
| Ollama | Your Mac, or Ollama's servers if you pick a hosted model | Free on your Mac; a hosted model may need a paid Ollama plan | Ollama installed and running |
| OpenAI | To OpenAI | Part of your ChatGPT plan, or you pay OpenAI for what you use | ChatGPT Plus or Pro, or an API key |
| Gemini | To Google | You pay Google | An API key |
| Claude | To Anthropic | You pay Anthropic | An API key |
