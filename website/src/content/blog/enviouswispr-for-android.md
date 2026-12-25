---
title: "EnviousWispr Is Now on Android"
description: "EnviousWispr is now a free dictation app for Android too. Tap the bubble beside your keyboard, speak, and finished text lands where you type. Your voice never leaves your phone."
topic: getting-started
pubDate: 2026-10-28
updatedDate: 2026-12-25
tags: ["announcement", "android", "privacy", "dictation"]
author: "Saurabh Vaish"
keywords: ["dictation app for android", "free dictation app android", "private voice to text android", "on-device speech to text android", "enviouswispr android"]
faqs:
  - question: "Is EnviousWispr for Android free?"
    answer: "Yes. There is no app subscription, trial, account, or ads. If you connect your own OpenAI, Anthropic, or Google Gemini key for cloud polish, that provider's charges and terms apply."
  - question: "Does my voice leave my phone?"
    answer: "No. Speech recognition runs on your phone and audio is never uploaded. Local AI polish runs on the phone too. With cloud polish using your own API key, selected text and your top saved custom words go straight to that provider while your audio stays on the phone."
  - question: "Which Android phones does it support?"
    answer: "Android 13 or newer on a 64-bit ARM phone with at least 6 GB of memory and about 1.2 GB of free storage for the two default models. Recent flagships work fastest, many mid-range phones run a bit slower, and entry-level or Android Go phones are not supported."
  - question: "Does it replace my keyboard?"
    answer: "No. You keep the keyboard you already use. A floating bubble appears beside a compatible text box, and the finished text lands at your cursor."
---

Nobody speaks in finished sentences, and that matters even more on a phone, where fixing a message with your thumbs is the slow part. EnviousWispr for Android brings free, open-source (GPLv3) on-device dictation to [Google Play](/android/), with no account, no subscription, and no ads.

*Updated December 2026 for Google Play v0.5.1.*

## How it works on a phone

You keep the keyboard you already use. When you're replying to a school parent thread in Gmail or WhatsApp from the subway, a floating bubble appears above the keyboard beside any compatible text box. Tap it to start and tap the check when you're done, or hold it while you talk and let go to finish.

Your words land at the cursor in apps such as Gmail, WhatsApp, and Chrome. If an app refuses them, EnviousWispr tells you where they went, usually the clipboard or **History**, so you don't have to repeat yourself ([when text doesn't land](/help/android-text-did-not-land/)).

## Your voice stays on your phone

Speech recognition runs on your phone with **Parakeet Ultra** (downloaded by default) or optional **Cohere Small** (490 MB for 14 languages including Japanese, Chinese, Korean, and Arabic), and audio is never uploaded ([Android Model Downloads](/help/android-model-downloads/)). Once setup downloads the two starting models, dictation works offline.

Unlike the Mac app, which adds Apple Intelligence on macOS 26+, three sizes of EG-1, Ollama, and ChatGPT Plus or Pro sign-in, Android keeps AI polish focused on phone-sized choices. You can run polish on the phone with **S1-mini** (downloaded during setup) or optional **EG-1 Micro**, or connect your own OpenAI, Anthropic, or Google Gemini API key ([AI Polish on Android](/help/android-ai-polish/)). With cloud polish on, the selected text and your top saved custom words (including imported names) go directly to the provider you chose. Your audio stays on the phone either way, and nothing you dictate passes through Envious Labs. Limited usage and crash reports never include audio, dictated words, custom names, or keys, and feedback reports are always voluntary ([Privacy on Android](/help/android-privacy/)).

## Writing that is ready to send

EnviousWispr removes filler words and cleans up punctuation as you go. With **S1-mini**, the **AI Polish** tab lets you set **Tone** (`Casual`, `Semi-casual`, `Semi-formal`, `Formal`), **Structure** (`Prose`, `Lists`), and **Context** (`General`, `Email`). Picking **Email** asks S1-mini to lay out a greeting and sign-off you dictate as an email, though you should still give the result a quick look.

Under **Dictionary**, add names and terms you use, teach common mishearings, or let **Self-Learning Dictionary** pick up corrections. You can also save **Snippets** for links and blocks you send often, while **History** keeps completed dictations on your phone ready to copy again.

## What you need

EnviousWispr for Android supports phones meeting these specs:

- **OS and hardware:** Android 13 or newer on a 64-bit ARM phone with at least 6 GB of memory.
- **Storage:** About 1.2 GB of free space for the two default models (`Parakeet Ultra` and `S1-mini`), with Wi-Fi recommended for setup.
- **Performance:** Works best on recent flagships such as the Galaxy S26 Ultra and Pixel 8; many mid-range phones run a few seconds slower, while entry-level phones with older processors and Android Go phones aren't supported ([Android phone requirements](/help/android-phone-requirements/)).

## Get started

Install it from [Google Play](/android/). Setup walks you through the model downloads, microphone permission, and the Accessibility access EnviousWispr uses to place your words, then lets you try a dictation before finishing setup. If you run into a snag, visit the [Android help section](/help/android/).

If you already use EnviousWispr on your Mac, the two apps stay separate with no account, so your **History** and **Dictionary** live on each device.
