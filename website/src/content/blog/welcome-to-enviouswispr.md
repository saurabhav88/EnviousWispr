---
title: "EnviousWispr: Free, Private Dictation for Mac"
description: "EnviousWispr is a free, open-source dictation app for Apple Silicon Macs with local speech recognition, on-device AI polish, and private meeting notes."
topic: getting-started
pubDate: 2026-03-25
updatedDate: 2026-12-19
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

Most dictation apps ask for two things you should not have to give up: a monthly bill and your microphone recordings sent to someone else's server.

EnviousWispr is a free, open-source dictation app for Mac. Hold a key, talk naturally, and let go. Your Mac turns your voice into clean text and drops it where your cursor was when you started. There is no account, no trial timer, and no usage limit.

If you also dictate on your phone, there is a separate free [EnviousWispr for Android](/android/) app on Google Play.

## What your Mac needs

EnviousWispr is licensed under GPLv3 and built for Apple Silicon Macs.

| Requirement | What you need |
|---|---|
| Mac hardware | Apple Silicon M1 or newer; Intel Macs are not supported |
| macOS version | macOS 14 Sonoma or later |
| Phone companion | Separate free Android app for Android 13+, 64-bit, 6 GB+ memory |

## How local dictation works

1. **Record.** Hold Right Option to speak, or set another key under **Keybinds** > **Recording**. To go hands-free for up to an hour, double-press your keybind or press Space while holding a standalone modifier key. If your mic is still warm from a recent dictation, a half-second pre-roll buffer catches your first syllable.
2. **Transcribe.** Speech recognition runs on your Mac. The default **Fast** engine uses Parakeet Ultra across 25 European languages with sub-second transcription for short dictations. A secondary engine covers 99+ languages. That second engine, **All Languages**, uses Whisper Large v3 Turbo on your Mac's GPU. Both write British spelling when you pick **English (UK)** with auto-detect off.
3. **Clean up and polish.** Filler removal, number and date formatting, and custom words run locally first in plain code. Across 2,064 English formatting test cases, those rules matched 99.7% of expected text ([how we test EnviousWispr](/help/how-we-test-enviouswispr/)). Optional AI polish tidies grammar, paragraphs, and lists afterward, adding time that scales with length.
4. **Paste.** With Accessibility permission granted, EnviousWispr aims for the text box where your cursor sat when recording began. For a successful clipboard paste into a local app, **Restore clipboard after paste** normally puts your previous clipboard back. If a window closed or an app blocks paste, EnviousWispr leaves the text on your clipboard and alerts you. A few apps do not expose cursor state, so a missed paste there can go unnoticed.

**What you say:**
> hey just wanted to follow up on the design review from this morning um the team agreed to go with the simplified navigation and we're cutting the sidebar for now Alex is going to update the mockups by Thursday and I'll schedule a final review for Friday afternoon

**What gets pasted:**
> Following up on this morning's design review. The team agreed to go with simplified navigation; the sidebar is cut for now. Alex will update the mockups by Thursday, and I'll schedule a final review for Friday afternoon.

## AI polish: on your Mac or with your own key

Pick where text rewriting runs under **AI Polish**:

| Option | Where it runs | What to know |
|---|---|---|
| **EG-1** | On your Mac | Our free model in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+: EG-1, EG-1 Mini, and EG-1 Micro |
| **Apple Intelligence** | On your Mac | Free and built in on macOS 26+ when Apple Intelligence is turned on in System Settings; older macOS skips to local basic cleanup |
| **S1-mini** | On your Mac | Free ~484 MB download for macOS 14+ with tone, structure, and context options |
| **Ollama (downloaded)** | On your Mac | Models pulled to your Mac run free and offline |
| **Ollama (hosted)** | Ollama's servers | Listed under **Runs on Ollama's servers**; needs Ollama sign-in and may need a paid plan |
| **OpenAI, Gemini, or Claude** | Provider's servers | Opt-in; text goes straight from your Mac to that provider. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |

You can also switch **Enable AI Polish** off to keep local filler cleanup, formatting, and custom words alone.

## Built-in tools in v2.6.3

- **Self-Learning Dictionary.** When you fix a misheard word in a supported field, EnviousWispr can check the edit locally and save it to **Dictionary** > **Your Words**. You can also turn on Vocabulary Packs, sync Contacts, or highlight a readable word and press **Control Shift W** to open the **Quick Add** confirmation panel.
- **Snippets.** Say your keyword, `backslash` by default, plus a trigger to paste saved blocks or live `{{date}}`, `{{time}}`, and `{{clipboard}}` fill-ins.
- **EnviousMeet (Beta, for Mac).** No bot joins your call, and everything runs free and open source inside the dictation app you already use: audio stays on your Mac, and your transcript, notes, and details stay local when using an on-Mac summary engine. Those engines include **EG-M** on Macs with 16 GB+ memory, **Apple Intelligence** on macOS 26+ with Apple Intelligence turned on, or a downloaded Ollama model. Cloud summary engines send transcript text, notes, and meeting details to your chosen provider. Always tell participants and get consent where the law requires it. See the [EnviousMeet page](/meetings/).
- **Transcribe a File.** Drop audio or video files into **Transcribe a File**, or use **Share** > **Transcribe with EnviousWispr** in Finder or Voice Memos, for local transcription, speaker labels, and SRT or WebVTT subtitles.
- **Record and translate.** Set an optional translation keybind under **Keybinds** > **Recording** to translate into 100 languages with OpenAI, Gemini, Claude, or an eligible Ollama hosted model. This option is greyed out when a local AI Polish model is selected. Your normal record key never translates.
- **Remote desktop paste.** Apple Screen Sharing pastes with `Cmd+V` when **Use Shared Clipboard** is on. Other recognized remote desktop and VM apps start at **Off (copy only)** under **Dictation Settings** > **Clipboard** > **Remote desktop paste**. Turn on clipboard sharing in the remote app, then choose `Ctrl+V (Windows / Linux)` or `Cmd+V (Mac)`. EnviousWispr leaves the dictation on your Mac clipboard after pasting into a recognized remote screen.

## Privacy and real-world checks

Your voice recording never leaves your Mac. During dictation, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. By default, **Save dictation recordings** is also on so playback recordings stay in **History** on your Mac until you delete them or change **App Settings** > **Recordings**.

Envious Labs never receives your audio, transcripts, or custom words. Separate anonymous usage and crash diagnostics contain no dictated text and can be switched off under **App Settings** > **Privacy** (with **Share usage metrics** on, filtered Settings search text may be sent if a search returns no results or you pick a sidebar page). Read our [privacy overview](/help/privacy-overview/) and [on-device vs cloud guide](/blog/on-device-vs-cloud-dictation-privacy/).

In an independent seven-app test on an M2 MacBook Pro, the Mostly Mac YouTube channel scored EnviousWispr joint first at 8.5 out of 10. It was also the only app in that test to get dictated app names right. Browse [our dictation comparisons](/compare/).

Download the `.dmg` from the [download section](/#download) or run `brew install --cask enviouswispr`. Next, read our [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/) or browse the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).
