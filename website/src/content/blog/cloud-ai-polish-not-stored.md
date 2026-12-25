---
title: "Cloud AI Polish: What Providers Receive and Keep"
description: "How EnviousWispr handles cloud AI polish with OpenAI, Gemini, Claude, and Ollama in v2.6.4, what store: false does, and what stays on your Mac."
topic: privacy-offline
pubDate: 2026-05-05
updatedDate: 2026-12-25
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
    answer: "On OpenAI and Gemini, setting store to false asks the provider not to keep that prompt and reply in server-side request history, regardless of project defaults. It is an API instruction rather than something your Mac can enforce, so each provider's API terms govern actual retention."
  - question: "Does Claude send store: false too?"
    answer: "No. In EnviousWispr v2.6.4, Claude polish requests, Faster polish calls, model probes, and cold session warm-ups connect directly to Anthropic's Messages API with your API key and no store: false field. Anthropic's API terms govern handling and retention."
  - question: "Are all Ollama models local and offline?"
    answer: "No. Models downloaded to your Mac run locally and never leave your machine. Ollama hosted models appear under Runs on Ollama's servers, require an Ollama sign-in, and may need a paid plan."
  - question: "What does Envious Labs see when I use cloud polish?"
    answer: "No voice audio, transcript text, custom words, or API keys. Cloud polish connects straight from your Mac to your chosen provider. See What Data Is Collected and Privacy Overview for full diagnostic details."
---

Before you paste an API key or sign into a cloud account, you probably want to know one thing: what leaves your Mac? In EnviousWispr, a free, open-source (GPLv3) dictation app for Apple Silicon Macs (macOS 14 Sonoma or later), microphone audio and speech recognition always stay on your Mac. If you turn on opt-in cloud polish under **AI Polish**, your chosen text goes straight from your Mac to that provider, with `"store": false` sent to OpenAI and Gemini, and not sent to Claude.

## What leaves your Mac for dictations vs files

When you pick **OpenAI**, **Gemini**, **Claude**, or an **Ollama hosted model**, EnviousWispr connects straight from your Mac to that provider. Envious Labs never sits in the middle, requires no account, and keeps your API keys and ChatGPT sign-in in the macOS Keychain.

What goes across the wire depends on whether you're dictating or importing a file:

- **Dictation:** Sends the transcript text after local cleanup, cleanup instructions, applicable custom words from **Dictionary** (held back when language detection is uncertain), the destination app name, and any locked or translation language for **Record and translate**, along with your API key, ChatGPT sign-in, or Ollama sign-in and ordinary network details such as your IP address.
- **Transcribe a File:** Sends only the transcript text, cleanup instructions, and your auth or sign-in. Custom words and the target app name are not sent ([AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/)).

Your voice stays on your Mac across every option. **Save new dictation audio** keeps local playback clips in **History** by default until deleted or expired under **App Settings > Recordings** ([History](/help/transcript-history/), [Privacy Overview](/help/privacy-overview/)).

Remember that [EnviousMeet](/meetings/) has a separate **Summary engine** choice under **EnviousMeet > Summaries**, so turning off **Enable AI Polish** doesn't stop cloud meeting summaries. When a cloud summary engine runs, it receives the meeting transcript, your typed notes, optional **About you** details, start time, recorded length, call app, and (when matched) calendar event title and invited people's names or email details, plus your name from the matched invite or macOS account if **Your name** is blank ([EnviousMeet guide](/help/enviousmeet-record-a-meeting/)).

## How each cloud provider behaves in v2.6.4

| Provider | Auth and path in `v2.6.4` | Sends `"store": false`? | Warm-ups and probes |
|---|---|---|---|
| **OpenAI (ChatGPT plan)** | OAuth sign-in for eligible ChatGPT Plus or Pro accounts; POSTs to `/v1/responses` with `stream: true` | **Yes** | Skips warm-up completely so it never spends your plan allowance ([Using Your ChatGPT Plan](/help/using-your-chatgpt-plan-for-ai-polish/)) |
| **OpenAI (API key)** | Your API key; `/v1/chat/completions`, or `/v1/responses` with `service_tier: "fast"` when **Faster polish** is on | **Yes** | Sends `"store": false` on model probes (`"Hi"`) and cold API-key warm-ups (`"."`); `GET` model-list checks have no body |
| **Google Gemini** | Your API key; `generateContent` and `streamGenerateContent?alt=sse` | **Yes** | Sends `"store": false` on model probes (`"Hi"`); sends no warm-up requests; `GET` model-list checks have no body |
| **Anthropic Claude** | Your API key; `api.anthropic.com/v1/messages` (supports **Faster polish** with `speed: "fast"`) | **No** | Sends model probes and cold session warm-ups (`maxTokens: 1`, `"."`) with no `"store": false`; `GET` model-list checks have no body |
| **Ollama (hosted)** | Separate **Runs on Ollama's servers** section with Ollama sign-in | N/A | Sends text to Ollama's servers; may require a paid Ollama plan |

On OpenAI and Gemini, `"store": false` is a flag on each request asking the provider not to save your prompt and reply in request history or server logs, regardless of account defaults. EnviousWispr can't enforce or verify what happens on their servers from your Mac, and each provider's published API terms govern actual retention. `GET` checks that ask which models exist on your account send no dictation text.

## Telling downloaded and hosted Ollama models apart

Ollama is the one name that can run either on your Mac or on someone else's servers, so EnviousWispr splits the two in **AI Polish**:

- **Models downloaded to your Mac:** Run locally on your hardware. Transcripts stay on your Mac, no internet is needed after download, and usage is free.
- **Ollama hosted models:** Listed under **Runs on Ollama's servers** and never picked automatically. They send transcript text to Ollama's servers under your Ollama sign-in, need internet, and may require a paid plan.

## Keeping everything on your Mac

To keep both audio and transcript text on your computer, turn **Enable AI Polish** off for basic local cleanup and custom words alone, or pick an on-Mac option under **AI Polish**:

- **EG-1:** Our own free on-device cleanup models in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+ (**EG-1** 96.8%, **EG-1 Mini** 95.6%, and **EG-1 Micro** 92.4% on our 1,462-case English cleanup test at [public cleanup benchmarks](/benchmarks/)). The EnviousWispr app is licensed under GPLv3, while the **EG-1** models are distributed under the **EG-1 Community Model License**.
- **Apple Intelligence:** Free and built into supported Macs on macOS 26+ when turned on in System Settings; earlier macOS versions skip AI polish and run local cleanup without AI.
- **S1-mini:** A free ~484 MB download for macOS 14+.
- **Downloaded Ollama models:** Local models you pull yourself.

For **EnviousMeet**, keep summaries on your Mac with **EG-M** (16 GB+ memory), **Apple Intelligence**, or a downloaded Ollama model.

Dictation audio stays on your Mac, and Envious Labs does not receive or process your transcripts, custom words, or API keys during dictation or AI Polish. For full diagnostic and telemetry details (including [Sending Feedback](/help/sending-feedback/)), read [What Data Is Collected](/help/what-data-is-collected/) and [Privacy Overview](/help/privacy-overview/), or compare providers in [Choosing an AI Polish Provider](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/).

You can inspect the `v2.6.4` connectors directly on GitHub: [`OpenAIConnector.swift`](https://github.com/saurabhav88/EnviousWispr/blob/v2.6.4/Sources/EnviousWisprLLM/OpenAIConnector.swift), [`OpenAIConnector+ChatGPTPlan.swift`](https://github.com/saurabhav88/EnviousWispr/blob/v2.6.4/Sources/EnviousWisprLLM/OpenAIConnector+ChatGPTPlan.swift), [`GeminiConnector.swift`](https://github.com/saurabhav88/EnviousWispr/blob/v2.6.4/Sources/EnviousWisprLLM/GeminiConnector.swift), [`ClaudeConnector.swift`](https://github.com/saurabhav88/EnviousWispr/blob/v2.6.4/Sources/EnviousWisprLLM/ClaudeConnector.swift), [`LLMModelDiscovery.swift`](https://github.com/saurabhav88/EnviousWispr/blob/v2.6.4/Sources/EnviousWisprLLM/LLMModelDiscovery.swift), and [`LLMNetworkSession.swift`](https://github.com/saurabhav88/EnviousWispr/blob/v2.6.4/Sources/EnviousWisprLLM/LLMNetworkSession.swift), or browse the [v2.6.4 source tree](https://github.com/saurabhav88/EnviousWispr/tree/v2.6.4).

## Frequently asked questions

### What does `store: false` actually do on OpenAI and Gemini?

On OpenAI and Gemini, setting `store` to `false` asks the provider not to keep that prompt and reply in server-side request history, regardless of project defaults. It is an API instruction rather than something your Mac can enforce, so each provider's API terms govern actual retention.

### Does Claude send `store: false` too?

No. In EnviousWispr `v2.6.4`, Claude polish requests, **Faster polish** calls, model probes, and cold session warm-ups connect directly to Anthropic's Messages API with your API key and no `store: false` field. Anthropic's API terms govern handling and retention.

### Are all Ollama models local and offline?

No. Models downloaded to your Mac run locally and never leave your machine. Ollama hosted models appear under **Runs on Ollama's servers**, require an Ollama sign-in, and may need a paid plan.

### What does Envious Labs see when I use cloud polish?

No voice audio, transcript text, custom words, or API keys. Cloud polish connects straight from your Mac to your chosen provider. See [What Data Is Collected](/help/what-data-is-collected/) and [Privacy Overview](/help/privacy-overview/) for full diagnostic details.
