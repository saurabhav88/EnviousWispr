---
title: "EnviousWispr: Free, Private Dictation for Mac"
description: "EnviousWispr is a free, open-source dictation app for Apple Silicon Macs with local speech recognition, on-device AI polish, and private meeting notes."
topic: getting-started
pubDate: 2026-03-25
updatedDate: 2026-12-25
tags: ["announcement", "privacy", "dictation", "macos", "on-device"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "enviouswispr"
  - "free mac dictation app"
  - "private speech to text mac"
  - "on-device dictation macos"
  - "open source dictation mac"
---

Most dictation apps ask for two things you shouldn't have to give up: a monthly bill and your microphone recordings sent to someone else's server.

EnviousWispr gives you another way to work on Mac. Hold a key, talk naturally, and let go. Your Mac transcribes your speech locally, cleans it up, and drops finished text right where your cursor sat when you started. It's free, open source under GPLv3, and skips accounts, trial timers, and usage caps. If you also dictate on a phone, there's a separate free [EnviousWispr for Android](/android/) app on Google Play that lets you keep your own keyboard and includes **EG-1 Micro** cleanup, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** ([compare Android offline voice-to-text apps](/compare/best-offline-voice-to-text-android/)).

## What your Mac needs

| Requirement | What you need |
|---|---|
| Mac hardware | Apple Silicon M1 or newer; Intel Macs are not supported |
| macOS version | macOS 14 Sonoma or later |
| Phone companion | Separate free [Android app](/android/) (Android 13+, 64-bit ARM, 6 GB+ memory) with **EG-1 Micro**, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** while you keep your own keyboard |

## How local dictation works

1. **Record.** Hold Right Option to speak, or pick another key under **Keybinds > Recording**. Double-press your keybind or press Space while holding a standalone modifier key to go hands-free for up to an hour. When your mic is already warm from a recent take, a half-second pre-roll buffer helps catch an early start.
2. **Transcribe.** Speech recognition runs on your Mac with four local models. Parakeet Ultra handles 25 European languages with sub-second transcription for short dictations. Cohere Large and Cohere Small cover 14 languages, and Whisper Large v3 Turbo covers 99+ languages on your Mac's GPU. **English (UK)** works across every model for British spelling.
3. **Clean up and polish.** Filler removal, number and date formatting, and custom words run locally first in plain code, matching 99.7% of expected formatting across 2,064 English test cases ([how we test EnviousWispr](/help/how-we-test-enviouswispr/)). AI polish tidies grammar, paragraphs, and lists afterward, taking a bit longer on longer takes.
4. **Paste.** With Accessibility permission granted, EnviousWispr pastes into the text box where your cursor was when recording began, and **Restore clipboard after paste** puts your previous clipboard back in local apps. If a window closed or an app refuses paste, it leaves the text on your clipboard and alerts you. See [Clipboard Preservation](/help/clipboard-preservation/) for app-specific edge cases.

Say you're wrapping up an afternoon and tell Diana: "Hey Diana, quick update on the Q1 hardware shipment, um the supplier pushed delivery to Wednesday morning, let me know if we need to move the staging test." Mail receives clean text ready to send without a second pass: "Hey Diana, quick update on the Q1 hardware shipment. The supplier pushed delivery to Wednesday morning. Let me know if we need to move the staging test."

## AI polish on your Mac or with your own key

Click the menu bar icon and choose **Open EnviousWispr**, then open **AI Polish** to decide where rewriting runs:

| Option | Where it runs | What to know |
|---|---|---|
| **EG-1** | On your Mac | Our own free on-device cleanup models in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) (EG-1 Community Model License) for macOS 14+: **EG-1** (96.8%), **EG-1 Mini** (95.6%), and **EG-1 Micro** (92.4%) on our 1,462-case English cleanup test ([benchmarks](/benchmarks/)) |
| **Apple Intelligence** | On your Mac | Free and built in on macOS 26+ when turned on in System Settings; earlier macOS skips to basic local cleanup |
| **S1-mini** | On your Mac | Free ~484 MB download for macOS 14+ with Tone, Structure, and Context controls |
| **Ollama (downloaded)** | On your Mac | Models you pull to your Mac run free and offline |
| **Ollama (hosted)** | Ollama's servers | Listed under **Runs on Ollama's servers**; needs Ollama sign-in and may need a paid plan |
| **OpenAI, Gemini, or Claude** | Provider's servers | Opt-in; text goes straight from your Mac. OpenAI works with a ChatGPT Plus or Pro sign-in (no API key) or your own API key; Gemini and Claude use your own API key. |

You can also switch **Enable AI Polish** off to stick with local filler cleanup, formatting, and custom words alone.

## Built-in tools in v2.6.4

- **Self-Learning Dictionary.** Fix a misheard word in a supported field and EnviousWispr can check the edit locally and save it under **Dictionary > Your Words**. Turn on Vocabulary Packs, import Contacts, or highlight a readable word and press **Control Shift W** for **Quick Add**.
- **Snippets.** Say your keyword (backslash by default) plus a trigger to paste saved blocks or live `{{date}}`, `{{time}}`, and `{{clipboard}}` fill-ins.
- **EnviousMeet (Beta, for Mac).** Free, open-source meeting notes inside the dictation app you already use: no bot joins your call, audio stays on your Mac, and transcripts are written locally. Summaries stay local with **EG-M** (16 GB+ memory), **Apple Intelligence** (macOS 26+), or a downloaded Ollama model, or go to your chosen cloud summary provider while audio still stays on your Mac. On macOS 14.2 or later, EnviousMeet can also offer to record 22 browser calling services such as Google Voice. Always tell participants and get consent where required ([EnviousMeet](/meetings/)).
- **Transcribe a File.** Drop audio or video files into **Transcribe a File**, or choose **Share > Transcribe with EnviousWispr** in Finder or Voice Memos, for local transcription, speaker labels, and SRT or WebVTT subtitles.
- **Record and translate.** Set an optional translation keybind under **Keybinds > Recording** to translate into 100 languages with OpenAI (ChatGPT Plus or Pro sign-in or API key), Gemini, Claude, or a confirmed hosted Ollama model. If no cloud model is active, Keybinds shows the inline note **To turn this on, choose a cloud model in AI Polish.**
- **Faster polish and quiet updates.** OpenAI and Claude API-key users get an optional **Faster polish** switch under **AI Polish**, and **App Settings > Appearance** adds **Install updates automatically** so updates can install while the app is idle.
- **Remote desktop paste.** Apple Screen Sharing pastes with `Cmd+V` when **Use Shared Clipboard** is on. Other recognized remote desktop and VM apps start at **Off (copy only)** under **Dictation Settings > Clipboard > Remote desktop paste**, with optional `Ctrl+V (Windows / Linux)` or `Cmd+V (Mac)` shortcuts.

## Privacy and real-world checks

Your voice recording never leaves your Mac. By default, **Save new dictation audio** is on under **App Settings > Recordings** so playback clips stay locally on your **Dictations** cards in **History** until you delete them or adjust your retention window ([History](/help/transcript-history/), [Privacy Overview](/help/privacy-overview/)).

Dictation audio stays on your Mac, and Envious Labs does not receive or process your transcripts or custom words during dictation or AI Polish. For full diagnostic details and data handling (including [Sending Feedback](/help/sending-feedback/)), see [What Data Is Collected](/help/what-data-is-collected/), our [Privacy Overview](/help/privacy-overview/), and [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/). You can also compare local vs cloud paths in [on-device vs cloud dictation](/blog/on-device-vs-cloud-dictation-privacy/).

In our December 2026 public cleanup benchmark on 1,462 English dictations, **EG-1** scored 96.8%, **EG-1 Mini** scored 95.6%, and **EG-1 Micro** scored 92.4% ([benchmarks](/benchmarks/)). And in an independent seven-app test on an M2 MacBook Pro, the Mostly Mac YouTube channel scored EnviousWispr joint first at 8.5 out of 10, and it was the only app tested to get dictated app names right. Browse [our dictation comparisons](/compare/).

Download the `.dmg` from the [download section](/#download) or run `brew install --cask enviouswispr`. When you're ready, follow our [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/) or inspect the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).
