---
title: "Speak in One Language, Paste in Any of 100 on Mac"
description: "Use EnviousWispr's Record and translate keybind on Mac to transcribe locally and translate into 100 languages through a cloud AI Polish model without changing your main key."
topic: writing-productivity
pubDate: 2026-12-19
updatedDate: 2026-12-25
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
  - question: "Why isn't the Record and translate key field shown in Keybinds?"
    answer: "When AI Polish is off, set to a local model (EG-1, S1-mini, Apple Intelligence, or downloaded Ollama), or set to an unconfirmed Ollama model, Keybinds shows a link note to AI Polish instead of the key field. Pick a cloud model in Claude, OpenAI (API key or ChatGPT Plus/Pro plan), Gemini, or confirmed hosted Ollama to enable it."
  - question: "Does Record and translate work completely offline with EG-1 or Apple Intelligence?"
    answer: "No. Speech recognition runs locally on your Mac, while translation requires a cloud model in AI Polish: OpenAI, Claude, Gemini, or a confirmed Ollama hosted model. Local models like EG-1, S1-mini, Apple Intelligence, and downloaded Ollama models don't translate."
  - question: "Does my voice audio leave my Mac when translating?"
    answer: "No. Audio never leaves your Mac. EnviousWispr transcribes on Apple Silicon first, then sends only text, translation instructions, custom words, and usually the active app name straight from your Mac to your chosen provider."
  - question: "What happens if translation fails or my dictation is very short?"
    answer: "Very short takes stay untranslated in the language you spoke: 3 words or fewer for space-separated languages, or fewer than 10 non-whitespace characters for scripts without spaces. If translation fails or times out, EnviousWispr keeps and delivers your original spoken-language text."
---

Suppose you message Mateo in Spanish about a delivery window, then immediately need to drop an English update into your US team's channel. Switching language settings back and forth twice every hour gets old fast.

In EnviousWispr (a free Mac dictation app for Apple Silicon, macOS 14 or newer, GPLv3), a dedicated **Record and translate** keybind (added in version 2.6.3) lets you leave your main dictation key untouched. Hold your normal key to dictate in the language you spoke, and hold **Record and translate** whenever you want speech transcribed on your Mac and translated into any of 100 target languages using your chosen cloud AI Polish model.

## Keep your normal record key untouched

Earlier builds tucked translation inside **AI Polish** as an output-language menu, which meant remembering to turn it off before your next same-language note. That menu is gone now, replaced by a separate shortcut under **Keybinds** > **Recording**.

- **Your main record key stays in the spoken language.** Speak Spanish, German, Hindi, or English with your regular key and you get text in that language.
- **Dedicated shortcut and language picker.** **Record and translate** starts unset until you pick keys. Beside it, **Translate into** opens a searchable list of 100 languages (defaulting to English, or keeping the language from an earlier build).
- **Same recording flow.** **Record and translate** follows your existing **Recording mode** and paste/clipboard settings without opening the app window.

Say **Translate into** is set to English and you hold **Record and translate** to reply to Mateo: *"Hola equipo, movemos la demo al jueves porque faltan las pruebas de integración."* EnviousWispr pastes *"Hi team, we're moving the demo to Thursday because the integration tests are still missing."* Hold your normal key for the next Spanish note to Mateo right after, and Spanish lands cleanly where your cursor sits.

On the speech side, **Parakeet Ultra** hears 25 European languages, **Cohere Large** and **Cohere Small** hear 14, and **Whisper** (Whisper Large v3 Turbo) covers 99+ languages, all on your Mac. Make sure your chosen speech model supports the language you're speaking under **Dictation Settings** > **Engine**.

## What enables Record and translate

If you haven't picked a cloud model yet, the key field and **Translate into** line stay hidden under **Keybinds** > **Recording**, and the row displays `"To turn this on, choose a cloud model in AI Polish."` (with **AI Polish** linking straight to that page).

| AI Polish choice | Keybinds row | What happens when you press it |
| --- | --- | --- |
| **EG-1**, **S1-mini**, **Apple Intelligence**, downloaded Ollama, or **Off** | Shows the **AI Polish** link note | Key field stays hidden; local models stay offline for same-language cleanup. |
| **Claude**, **OpenAI**, or **Gemini** (cloud model chosen, no key or sign-in yet) | Key field active | You can set a shortcut once a cloud model is picked, though translating needs a saved API key (or ChatGPT Plus/Pro sign-in for OpenAI). |
| **Claude**, **OpenAI**, or **Gemini** (cloud model chosen + valid auth) | Ready | Translates directly using your API key, or your OpenAI ChatGPT Plus or Pro plan sign-in. |
| Confirmed **Ollama** hosted model | Ready | Translates on Ollama's servers using your Ollama sign-in (may need a paid Ollama plan). |

Two small traps to watch for: Claude, OpenAI, and Gemini all require picking a specific cloud model in **AI Polish** (none is preselected), and Ollama appears on both sides (a downloaded Ollama model runs locally and won't translate, while an unconfirmed Ollama model also keeps the row inactive). If you use OpenAI without an API key, see [Using Your ChatGPT Plan for AI Polish](/help/using-your-chatgpt-plan-for-ai-polish/).

## What stays on your Mac and what leaves it

Voice audio never leaves your Mac. EnviousWispr transcribes your speech on Apple Silicon first, then sends your transcript, cleanup and translation instructions, applicable custom words from **Your Words**, and usually the active app name straight from your Mac to OpenAI, Anthropic, Google, or Ollama under your own account, with no Envious Labs server in between. Read the full request breakdown in [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).

## Short takes, failures, and keeping names intact

- **Very short takes stay in the spoken language.** Takes of 3 words or fewer (or fewer than 10 non-whitespace characters in scripts without spaces like Chinese, Japanese, or Thai) skip translation rather than guessing from too little context. Same-language takes also skip translation.
- **Failed translations keep your words.** If a request times out, fails, or lacks valid sign-in or an API key, EnviousWispr keeps and delivers your original spoken-language text and shows `"Couldn’t translate. Your original-language text was kept."`
- **Protect names across alphabets.** Add teammates, clients, and product names under **Dictionary** > **Your Words** so translation keeps your exact spelling instead of transliterating them.

Read the full walkthrough in [Multi-Language Dictation](/help/multi-language-dictation/), or compare the four local speech models in [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).
