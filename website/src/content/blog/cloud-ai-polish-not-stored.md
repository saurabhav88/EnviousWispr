---
title: "Cloud AI Polish: What Providers Receive and Keep"
description: "How EnviousWispr handles cloud AI polish with OpenAI, Gemini, Claude, and Ollama in v2.6.3, what store: false does, and what stays on your Mac."
topic: privacy-offline
pubDate: 2026-05-05
updatedDate: 2026-12-19
tags: ["privacy", "ai-polish", "byok", "openai", "gemini", "claude", "ollama"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "cloud ai polish privacy"
  - "openai store false"
  - "gemini store false"
  - "claude api polish privacy"
  - "ollama local vs hosted"
faqs:
  - question: "What does store: false actually do on OpenAI and Gemini?"
    answer: "On OpenAI and Gemini, setting store to false asks the provider not to keep that request and response in server-side history, independent of project defaults. It is a request flag; each provider's published API terms govern actual retention."
  - question: "Does Claude send store: false too?"
    answer: "No. In EnviousWispr v2.6.3, Claude requests use your own Anthropic API key directly against Anthropic's Messages API without a store: false field. Anthropic's API terms govern request handling and retention."
  - question: "Are all Ollama models local and offline?"
    answer: "No. Models downloaded to your Mac run locally and never leave your machine. Ollama hosted models run on Ollama's servers, require signing in to Ollama, and may need a paid plan. EnviousWispr lists hosted models separately."
  - question: "What does Envious Labs see when I use cloud polish?"
    answer: "Nothing. Your audio always stays on your Mac, and cloud polish text travels straight from your Mac to your chosen provider using your own key or Ollama session. Envious Labs is never in the middle."
---

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs (M1 or later, macOS 14+), with a separate free [Android app](/android/). Audio never leaves your Mac on any setting, and AI cleanup runs locally by default.

If you opt into cloud polish under **AI Polish** with **OpenAI**, **Gemini**, **Claude**, or an **Ollama hosted model**, transcript text leaves your Mac to be rewritten. Here is what gets sent, how each provider handles retention signals in v2.6.3, and how to verify it yourself.

## What leaves your Mac, and what stays

With cloud polish selected, your Mac connects directly to the provider you chose. Envious Labs has no server in the middle, requires no account, and never sees your audio, transcript, or API key (keys stay in the macOS Keychain).

A cloud polish call sends:

- **The transcript text** for that dictation (after local deterministic cleanup and dictionary matching).
- **Cleanup instructions and custom words** from **Dictionary** (held back if language detection is uncertain).
- **The target app name** and your **locked language** or target language when using **Record and translate**.
- **Your credential** (API key for OpenAI, Gemini, or Claude, or your Ollama session for hosted models).

Voice audio never leaves your Mac: an encrypted local backup protects recordings during capture and deletion is requested once text saves. **History** stays local too. Note that [EnviousMeet](/meetings/) summaries have a separate **Summary engine** choice under **EnviousMeet** > **Summaries**; a cloud summary engine receives the meeting transcript, notes, and meeting details ([AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/)).

## OpenAI and Gemini: `"store": false` in every payload

In v2.6.3, EnviousWispr sets `"store": false` in the JSON body on every prompt request to OpenAI and Google Gemini:

- **OpenAI:** Chat Completions polish requests (`Sources/EnviousWisprLLM/OpenAIConnector.swift`), model-availability probes (`Sources/EnviousWisprLLM/LLMModelDiscovery.swift`), and cold session warm-up requests (`Sources/EnviousWisprLLM/LLMNetworkSession.swift`) all send `"store": false`.
- **Gemini:** `generateContent` and `streamGenerateContent` polish requests (`Sources/EnviousWisprLLM/GeminiConnector.swift`) and model-availability probes (`Sources/EnviousWisprLLM/LLMModelDiscovery.swift`) send `"store": false`. (Gemini does not send warm-up requests in v2.6.3, and model-list checks on both providers are `GET` requests with no JSON body.)

`"store": false` asks the provider not to retain that prompt and response in server-side request history, regardless of account defaults. Two limits apply: it is an instruction rather than client-enforced cryptography, and each provider's API terms govern actual retention.

## Claude: your own API key, without `"store": false`

Anthropic **Claude** (`Sources/EnviousWisprLLM/ClaudeConnector.swift`) sends requests directly from your Mac to `https://api.anthropic.com/v1/messages` using your `x-api-key`.

Unlike OpenAI and Gemini, **Claude requests in v2.6.3 do NOT include `"store": false`** on polish calls, model-availability probes, or session warm-up calls. Anthropic's commercial API terms and retention policy govern how requests are handled on Anthropic's servers.

## Ollama: downloaded models vs hosted models

Ollama spans two distinct setups:

- **Models downloaded to your Mac:** Run locally on your own hardware. No transcript leaves your Mac, no internet is needed after download, and usage is free.
- **Ollama hosted models:** Listed separately under **Runs on Ollama's servers** and never picked automatically. They send transcript text to Ollama's servers under your Ollama sign-in, need internet, and may require a paid Ollama plan.

## Keep everything on your Mac

Under **AI Polish**, you can keep audio and text on your Mac with **EG-1** ([three sizes](/blog/meet-the-new-eg-1-three-sizes/), macOS 14+), **Apple Intelligence** (macOS 26+), **S1-mini** (~484 MB, macOS 14+), or a downloaded **Ollama** model, or turn **Enable AI Polish** off for deterministic cleanup alone.

Verify any of this in the GPLv3 code on [GitHub](https://github.com/saurabhav88/EnviousWispr), or read [on-device vs cloud dictation](/blog/on-device-vs-cloud-dictation-privacy/), [offline Mac dictation](/blog/macos-dictation-offline-private/), and [why audio stays local](/why-offline/).

## Frequently asked questions

### What does `store: false` actually do on OpenAI and Gemini?

On OpenAI and Gemini, setting `store` to `false` asks the provider not to keep that request and response in server-side history, independent of project defaults. It is a request flag; each provider's published API terms govern actual retention.

### Does Claude send `store: false` too?

No. In EnviousWispr v2.6.3, Claude requests use your own Anthropic API key directly against Anthropic's Messages API without a `store: false` field. Anthropic's API terms govern request handling and retention.

### Are all Ollama models local and offline?

No. Models downloaded to your Mac run locally and never leave your machine. Ollama hosted models run on Ollama's servers, require signing in to Ollama, and may need a paid plan. EnviousWispr lists hosted models separately.

### What does Envious Labs see when I use cloud polish?

Nothing. Your audio always stays on your Mac, and cloud polish text travels straight from your Mac to your chosen provider using your own key or Ollama session. Envious Labs is never in the middle.
