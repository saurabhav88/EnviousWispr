---
title: "Speak in One Language, Paste in Any of 100 on Mac"
description: "EnviousWispr 2.6.3 adds a Record and translate keybind. Your voice transcribes locally on your Mac, and an eligible cloud AI Polish model delivers text in 100 languages without changing your main key."
topic: writing-productivity
pubDate: 2026-12-19
updatedDate: 2026-12-20
tags: ["translation", "multilingual", "keybinds", "dictation", "macos"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "record and translate mac"
  - "dictate and translate 100 languages"
  - "multilingual dictation mac"
  - "enviouswispr translation"
  - "voice translation mac"
faqs:
  - question: "Why is the Record and translate row greyed out in Keybinds?"
    answer: "In v2.6.3, the row stays greyed out and does nothing when AI Polish is off, set to a local model like EG-1, S1-mini, Apple Intelligence, or a downloaded Ollama model, or set to an Ollama model not recognized as eligible. Choosing Claude, OpenAI, or Gemini makes the row active, though completing a translation still requires a saved API key. From v2.6.4, OpenAI can also translate with an eligible ChatGPT Plus or Pro plan."
  - question: "Does Record and translate work completely offline with EG-1 or Apple Intelligence?"
    answer: "No. Speech recognition runs locally on your Mac, while translation in v2.6.3 requires an eligible cloud model in AI Polish: Claude, OpenAI, Gemini, or an eligible Ollama hosted model. Local models like EG-1, S1-mini, Apple Intelligence, and downloaded Ollama models do not translate."
  - question: "Does my voice audio leave my Mac when translating?"
    answer: "No. Audio never leaves your Mac. EnviousWispr transcribes your voice on Apple Silicon first, then sends only the transcript, cleanup and translation instructions, applicable custom words, and the name of the app you are dictating into, when available, straight from your Mac to your chosen cloud provider."
  - question: "What happens if translation fails or my dictation is very short?"
    answer: "Very short takes stay untranslated in the language you spoke: 3 words or fewer for word-counted languages, or fewer than 10 non-whitespace characters for scripts without spaces. If translation fails or times out, EnviousWispr keeps your original spoken-language text, shows a notice, and delivers it using your normal paste and clipboard settings."
---

Switching dictation language settings back and forth every time you write to an international teammate slows you down.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs on macOS 14 Sonoma or later, licensed under GPLv3. There is also a separate free Android app. In version 2.6.3, the Mac app adds a dedicated **Record and translate** keybind.

Hold your normal record key to dictate locally in the language you spoke. Use **Record and translate** when you want EnviousWispr to transcribe your speech on your Mac and send that transcript straight to an eligible cloud AI Polish model (Claude, OpenAI, Gemini, or an eligible hosted Ollama model) to deliver a translation in any of 100 target languages under your normal paste and clipboard settings.

## Keep your normal record key untouched

Earlier versions tucked translation inside **AI Polish** as an output-language menu. That meant remembering to switch it off before dictating in your primary language again. In v2.6.3, that menu is gone and replaced by a separate shortcut under **Keybinds** > **Recording**.

- **Your normal record key never translates.** Speak Spanish, German, Hindi, or English with your main key and you get text in that same language.
- **Dedicated shortcut and language picker.** **Record and translate** starts unset until you assign keys. Beside it, **Translate into** opens a searchable list of 100 languages. It defaults to English or carries over the translation language you picked in an earlier build.
- **Same recording and delivery rules.** Pressing it follows your existing **Recording mode** and delivers text using your usual paste and clipboard settings.

Say **Translate into** is set to English and you hold **Record and translate** while speaking Spanish.

> **What you say:** "Hola equipo, movemos la demo al jueves porque faltan las pruebas de integración."
>
> **Delivered text:** "Hi team, we're moving the demo to Thursday because the integration tests are still missing."

Hold your normal record key for the next message in Spanish, and Spanish text goes through your normal paste and clipboard settings without opening Settings.

On the input side, Parakeet Ultra hears 25 European languages, Cohere Large and Cohere Small hear 14, and Whisper Large v3 Turbo covers 99+ languages, all locally. If your speech model does not know your language, switch to one that does under **Dictation Settings** > **Engine** so your speech transcribes accurately before translation runs.

## What enables Record and translate in v2.6.3

Here is what **Record and translate** needs before you assign a shortcut:

| AI Polish choice | Keybind row state | What happens when you press it |
| --- | --- | --- |
| EG-1, S1-mini, Apple Intelligence, downloaded Ollama model, or Off | Greyed out | The key does nothing. Local polish models stay offline for same-language cleanup. |
| Claude, OpenAI, or Gemini without a saved API key | Active | The row unlocks once a cloud model is picked, though requests still need a saved API key to translate. |
| Claude, OpenAI, or Gemini with a saved API key | Ready | Translates directly using your own saved API key. |
| Eligible Ollama hosted model | Ready | Translates on Ollama's servers using your Ollama sign-in. May require a paid Ollama plan. |

If EnviousWispr cannot confirm an Ollama model is an eligible hosted model, the row stays greyed out.

## Audio stays on your Mac; text goes to your provider

Speech recognition runs locally on Apple Silicon first, so your voice audio never leaves your Mac.

When translating, EnviousWispr sends four items straight from your Mac to OpenAI, Anthropic, Google, or Ollama's servers under your own account:

- The transcript text.
- Cleanup and translation instructions.
- Any applicable custom words from **Your Words**.
- The name of the app you are dictating into, when available.

Envious Labs never sits in the middle and never sees your text. Read full details on provider requests in [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).

## Short takes, failures, and keeping names intact

Three rules keep translation predictable during everyday work:

1. **Very short takes stay untranslated.** Tiny takes stay in the language you spoke rather than forcing a bad guess. That threshold is 3 words or fewer for space-separated languages, or fewer than 10 non-whitespace characters for scripts without spaces like Chinese, Japanese, or Thai.
2. **Failed translations keep your words.** If a request times out, fails, or lacks a valid API key, EnviousWispr keeps your spoken-language transcript. It delivers that original text under your normal paste and clipboard settings and displays `"Couldn't translate. Your original-language text was kept."`
3. **Protect names across scripts.** Unfamiliar names can get transliterated across writing systems. Add teammates, products, and client names under **Dictionary** > **Your Words** so the translation prompt keeps your preferred spelling.

Read full setup steps in [Multi-Language Dictation](/help/multi-language-dictation/), or compare the four speech models in [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).
