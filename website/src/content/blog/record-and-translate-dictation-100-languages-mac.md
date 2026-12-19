---
title: "Speak in One Language, Paste in Any of 100 on Mac"
description: "EnviousWispr 2.6.3 adds a dedicated Record and translate keybind to speak in one language and paste in 100 target languages without altering your main record key."
topic: writing-productivity
pubDate: 2026-12-19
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
    answer: "In EnviousWispr 2.6.3, Record and translate requires a Claude, OpenAI, or Gemini model (with a saved API key) or an eligible Ollama hosted model selected under AI Polish. When a local AI Polish model is active or AI Polish is off, the row stays greyed out and the key does nothing."
  - question: "Does Record and translate work completely offline with EG-1 or Apple Intelligence?"
    answer: "No. While your speech recognition runs locally on your Mac, translation requires one of the supported cloud models in AI Polish. Local models like EG-1, S1-mini, Apple Intelligence, and downloaded Ollama models do not enable Record and translate in v2.6.3."
  - question: "Does my voice audio leave my Mac when translating?"
    answer: "No. Audio never leaves your Mac. Your speech is transcribed locally on Apple Silicon first, and only the resulting text (plus any custom words you added) is sent directly from your Mac to your chosen cloud provider."
  - question: "What happens if translation fails or I only say two words?"
    answer: "Very short dictations stay in the language you spoke. If a translation fails or takes too long, EnviousWispr keeps your original spoken-language text and displays a notice so nothing is lost."
---

Switching dictation language settings back and forth every time you write to an international teammate or client slows everything down. **EnviousWispr** is a free, open-source (**GPLv3**) dictation app for Apple Silicon Macs (macOS 14 Sonoma or later, plus a separate Android app), and version 2.6.3 introduces a dedicated **Record and translate** keybind.

Hold your normal record key, and you dictate in the language you speak. Press your **Record and translate** key, and EnviousWispr transcribes what you said on your Mac and pastes it in any of **100 target languages**.

## Keep your normal record key untouched

In earlier builds, translation lived inside **AI Polish** as an output language menu, which meant remembering to turn it off before writing in your primary language again. In v2.6.3, that menu is gone and replaced by a separate shortcut under **Keybinds** > **Recording**:

- **Your normal record key never translates.** Speak Spanish, German, Hindi, or English with your main key and you get text in that same language.
- **Record and translate** has its own optional keybind row (unset until you assign keys) and a searchable **Translate into** list with **100 languages** (defaulting to English, or carrying over the language you chose in an earlier version).
- Pressing it uses your existing **Recording mode** (push-to-talk or toggle) and follows your normal paste and clipboard rules.

For example, say you keep **Translate into** set to English and speak Spanish into your **Record and translate** key:

> **What you say:** "Hola equipo, movemos la demo al jueves porque faltan las pruebas de integración."
>
> **What gets pasted:** "Hi team, we're moving the demo to Thursday because the integration tests are still missing."

Then hold your normal record key for the next message in Spanish, and Spanish text lands right away without touching Settings.

On the input side, EnviousWispr's **Fast** engine (Parakeet Ultra) covers 25 European languages and **All Languages** (Whisper Large v3 Turbo) covers 99+ spoken languages locally. If your spoken language is outside the 25 European languages, switch to **All Languages** under **Dictation Settings** > **Engine** so your speech is transcribed accurately before translation runs.

## Honest v2.6.3 requirements: cloud AI Polish only

Be clear on what **Record and translate** requires in v2.6.3 before assigning a shortcut:

- **Supported providers:** **Record and translate** works when **AI Polish** is set to **Claude**, **OpenAI**, or **Gemini** (using your own saved API key), or an **Ollama hosted model** that EnviousWispr recognizes as eligible for translation (requires your Ollama sign-in and, depending on Ollama, may require a paid plan).
- **Local models cannot translate here:** If **AI Polish** is set to **EG-1**, **S1-mini**, **Apple Intelligence**, a **downloaded Ollama model** running locally on your Mac, or switched off, the **Record and translate** row in **Keybinds** is **greyed out**, and pressing its key **does nothing**.

That separation keeps the UI honest: local polish models stay offline for same-language cleanup, while translation uses a cloud model you explicitly configure.

## Audio stays on your Mac; text goes to your chosen provider

Because transcription happens first on Apple Silicon using Parakeet or Whisper Large v3 Turbo, **your voice audio never leaves your Mac**.

Once transcription finishes, EnviousWispr sends only the transcript text (along with cleanup and translation instructions and custom words you added to **Your Words**) directly from your Mac to OpenAI, Anthropic (Claude), Google (Gemini), or Ollama's servers under your own account and terms. Envious Labs never sits in the middle and never sees your text. For full details on what each provider receives, check [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).

## Short takes, failures, and keeping names intact

Three practical behaviors keep translation predictable during real work:

1. **Very short dictations stay untranslated:** Quick one-word or two-word takes remain in the language you spoke rather than risking an awkward forced translation.
2. **Failed translations never lose your words:** If the provider times out or rejects a request, EnviousWispr pastes your original spoken-language transcript and notifies you (`"Couldn't translate. Your original-language text was kept."`).
3. **Protect names across scripts:** When translating between different writing systems, unfamiliar names can get transliterated. Add teammates, products, and client names under **Dictionary** > **Your Words** so the translation prompt keeps your exact preferred spelling.

Read the complete setup steps and language behavior in [Multi-Language Dictation](/help/multi-language-dictation/), or compare Parakeet and Whisper for spoken input in [Choosing a Speech Engine](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).
