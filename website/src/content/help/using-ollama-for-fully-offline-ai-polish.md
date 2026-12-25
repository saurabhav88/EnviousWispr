---
title: "Using Ollama for Fully Offline AI Polish"
description: "Set up Ollama, a free app that runs AI models on your Mac, so AI Polish works without an internet connection."
category: "ai-polish"
section: "Polish"
order: 6
keywords: ["ollama", "offline ai", "local ai", "local model", "llama", "run ai locally", "no internet ai", "free local", "set up ollama", "which ollama model", "ollama hosted models", "polish without internet"]
related: ["ollama-polish-not-working"]
updated: 2026-12-25
deflection: "can_resolve"
---
Ollama is a separate free app that runs AI models on your Mac. EnviousWispr can hand your dictation to one of those models to tidy it up. With a model you downloaded, you need no API key and no account after setup, and your text stays on your Mac.

If Ollama is not working for you, see [Ollama Polish Not Working](/help/ollama-polish-not-working/).

### Set up Ollama for AI Polish

You need an internet connection to install Ollama and download a model. After that, polish works offline.

No local model handled languages other than English well in our tests. If you dictate in another language, this is not the polish option to try first.

1. **Install Ollama.** Download the app from [ollama.com](https://ollama.com) and install it.
2. **Open Ollama.** Launch the app so it runs in the background.
3. **Choose Ollama in EnviousWispr.** Open **AI Polish**, turn on **Enable AI Polish** if it is off, click **Change**, and choose **Ollama** under **Your own setup**.
4. **Download a model.** Open **Download more models**, then click **Download** next to a model. If you prefer Terminal, run `ollama pull qwen2.5:3b` instead.
5. **Select your model.** Close the model list and pick your downloaded model from the **Model** menu. After you select it, the **AI Polish** card shows your model as active and your next dictation uses it.

EnviousWispr finds your installed models on its own, so they appear in the list without any configuration. You can download and remove local models from the same settings page.

### Which Ollama model should I pick?

Start with `qwen2.5:3b`, the model EnviousWispr suggests. It scored best of the local models we offer when we tested how well each one cleans up dictation.

| Model | Role | Notes |
| --- | --- | --- |
| `qwen2.5:3b` | Suggested (**Recommended**) | Best cleanup score in our local-model tests |
| `qwen3:0.6b` | Smallest **Recommended** | About a quarter the download size of `qwen2.5:3b` |
| `qwen2.5:7b` | Largest **Recommended** | Most careful of the three, slowest and largest |

The **Recommended** label beside each model comes from those tests, not from the model's size. Several of the smallest models produced no acceptable result at all in our tests, so download size does not tell you quality. If polish feels slow, pick a **Recommended** model rather than the smallest one you can find.

### Do Ollama's hosted models keep my text on my Mac?

No. Ollama offers two kinds of models. Models you download run on your Mac. Hosted models run on Ollama's own servers, so they send your transcribed text over the internet.

EnviousWispr lists hosted models under their own heading, **Runs on Ollama's servers**, and never selects one for you. To keep your text on your Mac, choose a model that is not in that group. A hosted model has an **Add** button instead of **Download**, and there is nothing on your Mac to remove.

### What happens if Ollama is not running?

The AI Polish step is skipped and you still get your text, without the AI clean-up. Ollama has to be running by the time polish starts, which is a moment after your speech finishes transcribing.

### Use AI Polish without installing another app

If you want AI Polish on your Mac without a separate app, try EG-1, the model Envious Labs built for this, or S1-mini by Superwhisper, the lightest option. Both download from inside EnviousWispr settings and need no other software. See [S1-mini by Superwhisper and Its Writing Style Settings](/help/s1-mini-by-superwhisper-and-writing-style/).
