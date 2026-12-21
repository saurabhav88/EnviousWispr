---
title: "Apple Intelligence Not Available"
description: "Why Apple Intelligence polish may be unavailable on your Mac, and what to do instead."
category: "troubleshooting"
section: "AI Polish Issues"
order: 6
keywords: ["apple intelligence missing", "apple intelligence greyed out", "cant use apple intelligence", "not available", "unavailable", "why cant i pick apple", "polish does nothing", "macos 15 apple intelligence"]
related: ["apple-intelligence-setup", "system-requirements"]
updated: 2026-12-21
deflection: "can_resolve"
---
Apple Intelligence polish needs macOS 26 or later, on a Mac that supports Apple Intelligence. Dictation keeps working normally when it is unavailable. If Apple Intelligence is your polish engine and your Mac runs a version earlier than macOS 26, the AI step is skipped and you get your cleaned-up text without AI polish. After a dictation, EnviousWispr can show a card with the next step: **System Settings** on macOS 26 when Apple Intelligence is turned off, or picking another model in **AI Polish**. To keep AI polish, choose EG-1 or another option.

### How do I find out why Apple Intelligence is unavailable?

Open **AI Polish** and select **Apple Intelligence**. EnviousWispr shows the status Apple reports for your Mac. For some statuses, Apple does not say the underlying cause.

### What are the common reasons?

- **macOS is too old.** Apple Intelligence polish needs macOS 26 or later. Check your version by choosing the Apple menu, then **About This Mac**. macOS 15 has Apple Intelligence, but apps like EnviousWispr cannot use it until macOS 26.
- **Apple Intelligence was not enabled at the last check.** On macOS 26, open **System Settings** > **Apple Intelligence & Siri** and turn it on. On macOS 27 or later, this status does not identify the cause. System Settings may not offer a fix. You can keep dictating or choose another model in **AI Polish**.
- **The model is not ready.** The on-device model may still be downloading. Try again later.
- **Your Mac does not support the feature.** Apple decides which Macs qualify. There is no way around that from inside EnviousWispr.

### What can I use instead of Apple Intelligence?

Pick EG-1, S1-mini, or an Ollama model you downloaded to polish your dictation text on your Mac. Or connect OpenAI, with your ChatGPT plan or an API key, or Gemini or Claude with your own API key. Those send your text to that company. Compare them in [_Choosing an AI Provider_](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/).
