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
    answer: "No voice audio, transcript text, custom words, or API keys. Cloud polish requests go straight from your Mac to your chosen provider using your own key or Ollama sign-in. Separate optional usage and crash diagnostics under App Settings > Privacy never include dictated content."
---

If you want a cloud model like OpenAI, Gemini, or Claude to polish your dictations, you deserve a plain answer. Here is what leaves your Mac and what happens on the other side.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/). Speech recognition always runs on your Mac, and AI cleanup runs locally by default. Cloud AI polish is strictly opt-in under **AI Polish**.

Here is how `v2.6.3` handles cloud polish, verified against the code.

## What leaves your Mac when you pick cloud polish

When you choose **OpenAI**, **Gemini**, **Claude**, or an **Ollama hosted model**, your Mac connects directly to that provider. Envious Labs does not sit in the middle, requires no account, and never sees your voice, your transcript, or your API key. Keys stay in the macOS Keychain.

A cloud polish request sends:

- **Your transcript text** for that dictation, after local filler cleanup and dictionary matching.
- **Cleanup instructions and applicable custom words** from **Dictionary**, held back when language detection is uncertain.
- **Context fields** such as the target app name, plus your locked language or target language when using **Record and translate**.
- **Authentication and network details:** Your API key for OpenAI, Gemini, or Claude, or your Ollama sign-in for hosted Ollama models. Requests also carry ordinary internet details like your IP address.

Your microphone audio never leaves your Mac. While recording, EnviousWispr writes an encrypted backup on your Mac and requests its deletion once text saves. Separately, **Save dictation recordings** is on by default so local playback recordings stay in **History** until you delete them or change **App Settings** > **Recordings**.

Remember that [EnviousMeet](/meetings/) has a separate **Summary engine** choice under **EnviousMeet** > **Summaries**. Choosing a cloud summary engine there sends the meeting transcript, your notes, and meeting details straight to that provider ([AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/)).

## How each cloud provider behaves in v2.6.3

| Provider | Connector in `v2.6.3` | Sends `"store": false`? | What to know |
|---|---|---|---|
| **OpenAI** | `OpenAIConnector.swift`, `LLMModelDiscovery.swift`, `LLMNetworkSession.swift` | Yes, on polish, model probes, and session warm-up | Asks OpenAI not to retain request history; model-list `GET` checks have no body |
| **Google Gemini** | `GeminiConnector.swift`, `LLMModelDiscovery.swift` | Yes, on `generateContent`, `streamGenerateContent`, and model probes | Gemini does not send warm-up requests in `v2.6.3`; model-list `GET` checks have no body |
| **Anthropic Claude** | `ClaudeConnector.swift` | **No** | Connects directly to `api.anthropic.com/v1/messages` using your `x-api-key` without `"store": false` |
| **Ollama (hosted)** | Separate **Runs on Ollama's servers** section | N/A | Uses your Ollama sign-in and sends text to Ollama's servers; may need a paid Ollama plan |

`"store": false` tells OpenAI and Gemini not to save your prompt and response in server-side request logs, independent of account defaults. Two limits still apply: it is an API instruction rather than client-enforced encryption, and each provider's API terms govern actual retention.

## Ollama: downloaded models vs hosted models

Because Ollama spans both local and cloud workflows, EnviousWispr separates the two in Settings:

- **Models downloaded to your Mac:** Run locally on your hardware. Transcripts stay on your Mac, no internet is required after download, and usage is free.
- **Ollama hosted models:** Listed under **Runs on Ollama's servers** and never picked for you automatically. They send transcript text to Ollama's servers under your Ollama sign-in, need internet, and may require a paid plan.

## Keeping everything on your Mac

To keep both audio and transcript text on your computer, pick any on-Mac option under **AI Polish**:

- **EG-1:** Our own free model in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+.
- **Apple Intelligence:** Built-in and free on **macOS 26 or later** when Apple Intelligence is turned on in System Settings. Earlier macOS skips AI polish and runs local deterministic cleanup.
- **S1-mini:** A free ~484 MB download for macOS 14+.
- **Downloaded Ollama models:** Local models you pull yourself.
- **AI Polish off:** Turn **Enable AI Polish** off to run filler removal, formatting, and custom words alone.

Envious Labs never receives your audio or dictated words. Optional anonymous usage and crash diagnostics contain no dictated content and can be switched off under **App Settings** > **Privacy**.

Inspect every line in the [v2.6.3 source tree on GitHub](https://github.com/saurabhav88/EnviousWispr/tree/v2.6.3), or read [on-device vs cloud dictation](/blog/on-device-vs-cloud-dictation-privacy/), [offline Mac dictation](/blog/macos-dictation-offline-private/), and [why audio stays local](/why-offline/).

## Frequently asked questions

### What does `store: false` actually do on OpenAI and Gemini?

On OpenAI and Gemini, setting `store` to `false` asks the provider not to keep that request and response in server-side history, independent of project defaults. It is a request flag; each provider's published API terms govern actual retention.

### Does Claude send `store: false` too?

No. In EnviousWispr `v2.6.3`, Claude requests use your own Anthropic API key directly against Anthropic's Messages API without a `store: false` field. Anthropic's API terms govern request handling and retention.

### Are all Ollama models local and offline?

No. Models downloaded to your Mac run locally and never leave your machine. Ollama hosted models run on Ollama's servers, require signing in to Ollama, and may need a paid plan. EnviousWispr lists hosted models separately.

### What does Envious Labs see when I use cloud polish?

No voice audio, transcript text, custom words, or API keys. Cloud polish requests go straight from your Mac to your chosen provider using your own key or Ollama sign-in. Separate optional usage and crash diagnostics under **App Settings** > **Privacy** never include dictated content.
