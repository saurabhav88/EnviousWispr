---
title: "How Offline Dictation Works on Mac and What Stays On Device"
description: "What runs offline on Mac dictation, what still needs an internet connection, and how EnviousWispr handles speech, polish, and hands-free input."
topic: privacy-offline
pubDate: 2026-03-11
updatedDate: 2026-12-25
tags: ["privacy", "dictation", "offline", "macos", "accessibility"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "offline dictation mac"
  - "macos dictation offline"
  - "private speech to text mac"
  - "on-device dictation mac"
  - "hands free dictation mac"
faqs:
  - question: "Does macOS have a built-in offline dictation option?"
    answer: "Yes, though Apple Dictation's on-device support depends on the language you choose in Keyboard settings. It stops after roughly 30 seconds of silence and has no built-in custom dictionary or snippets. EnviousWispr always transcribes on your Mac and keeps local polish offline too."
  - question: "Can EnviousWispr really work without an internet connection?"
    answer: "Yes, once your chosen models finish downloading. All four speech models, basic cleanup, EG-1, Apple Intelligence (on macOS 26+ when turned on), S1-mini, and downloaded Ollama models all work offline. OpenAI, Gemini, Claude, and hosted Ollama models require internet."
  - question: "What happens if I dictate offline while a cloud polisher is selected?"
    answer: "EnviousWispr still captures audio and transcribes locally on your Mac. When cloud polish cannot reach the provider, it drops back to the basic cleanup text from right before AI polish so you never lose your words."
  - question: "How do I tell if my Ollama model works offline?"
    answer: "Check which section you picked it from under AI Polish. Models you pulled to your Mac work offline with no sign-in. Models listed under Runs on Ollama's servers are hosted online, need an Ollama sign-in, and stop running without internet."
---

Hit your dictation shortcut at 35,000 feet and you find out quickly which tools actually run on your Mac and which ones stall behind a spinning indicator. A ten-second Airplane Mode test before you leave for the airport saves that surprise.

EnviousWispr keeps speech recognition on your Apple Silicon Mac (M1 or later, macOS 14 Sonoma or newer) and ships free under GPLv3, paired with a separate free [Android app](/android/) that lets you keep your own keyboard and brings **EG-1 Micro**, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** to your phone ([compare Android offline voice-to-text apps](/compare/best-offline-voice-to-text-android/)). Because your Mac handles transcription itself, dictation keeps working in flights, train tunnels, and basement rooms once your chosen models are downloaded.

## What works offline vs what needs internet

The rule is straightforward: transcription, basic cleanup, and on-Mac AI polish need no internet after their one-time download. Cloud polish, hosted Ollama models, **Record and translate**, and cloud meeting summaries need a connection, and drop back to clean local text if Wi-Fi cuts out.

| Feature | Works offline? | How it behaves |
|---|---|---|
| **Speech models (Parakeet Ultra, Cohere Large, Cohere Small, Whisper)** | Yes | Run locally on your Mac once downloaded. Audio never leaves your Mac. |
| **Basic cleanup, Dictionary, and Snippets** | Yes | Filler removal, number and date formatting, custom words, **Self-Learning Dictionary**, and **Snippets** run locally. |
| **EG-1 and S1-mini** | Yes | Our own free **EG-1** on-device cleanup models (`EG-1` 96.8%, `EG-1 Mini` 95.6%, `EG-1 Micro` 92.4% on our 1,462-case English test at [benchmarks](/benchmarks/), EG-1 Community Model License) and `S1-mini` run offline on macOS 14+. |
| **Apple Intelligence** | Yes | Built into supported Macs on macOS 26+ when turned on in System Settings (see **AI Polish** for macOS 27+ status). Earlier macOS skips to basic cleanup. |
| **Ollama (downloaded models)** | Yes | Models pulled to your Mac run locally without internet. |
| **Ollama (hosted models)** | No | Listed under **Runs on Ollama's servers**; sends text to Ollama, requires sign-in, and may need a paid plan. |
| **OpenAI, Gemini, Claude polish** | No | Sends transcript text straight from your Mac to that provider (OpenAI via your ChatGPT Plus or Pro plan or API key; Gemini and Claude via API key). |
| **Record and translate** | No | Translates into 100 languages via an eligible cloud AI Polish model; shows **To turn this on, choose a cloud model in AI Polish.** when off, local, or unverified. |
| **Transcribe a File** | Yes (local mode) | File transcription and speaker labels always run locally; local cleanup and polish work offline, while cloud file polish needs internet. |
| **EnviousMeet (Beta, for Mac)** | Yes (local mode) | Mic and macOS 14.2+ call-sound recording, local transcripts, speaker labels (with its two downloads), and on-Mac summaries (**EG-M** on 16 GB+ Macs, **Apple Intelligence**, or downloaded Ollama) work offline. |

Downloading models for the first time and checking for app updates require internet. Dictation audio stays on your Mac, and Envious Labs does not receive or process your transcripts or custom words during dictation or AI Polish; see [What Data Is Collected](/help/what-data-is-collected/), [Privacy Overview](/help/privacy-overview/), and [Sending Feedback](/help/sending-feedback/) for full diagnostic details.

## What happens when you dictate with Wi-Fi off

Click the menu bar icon and choose **Open EnviousWispr** if you want to check your setup before heading out, then dictate as usual:

1. **Speaking and hands-free lock.** Hold **Right Option** (or your chosen key) in **Push to Talk**, speak, and release. To lock hands-free for up to an hour (with a 1-minute warning), double-press your keybind within half a second, or press Space while holding a standalone modifier key in **Push to Talk** with Caps Lock off and no other modifier held. While the mic stays awake from a recent take, a half-second pre-roll buffer helps reduce first-word clipping. ([Hands-Free Mode](/help/hands-free-mode-long-dictation/).)
2. **Transcribing on your Mac.** **Parakeet Ultra** handles 25 European languages with sub-second transcription on short dictations (0.2 s after 30 s of speech on an M6 Mac mini with 16 GB). **Cohere Large** and **Cohere Small** cover 14 languages, and **Whisper** covers 99+ languages on your GPU. ([Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).)
3. **Falling back if a cloud polisher is unreachable.** Say you forget to switch off OpenAI before boarding and dictate: "Flight landed early in Zurich, moving tomorrow's check-in to 9 a.m. with Nadia." When the network call fails, EnviousWispr doesn't stall or throw away your take. It hands back the basic cleanup version from right before AI polish: "Flight landed early in Zurich, moving tomorrow's check-in to 9 a.m. with Nadia."

## What stays saved on your Mac

By default, **Save new dictation audio** is on under **App Settings > Recordings**, keeping local playback clips on your Mac until you delete them or change your keep period or 2 GB warning action ([History](/help/transcript-history/), [Privacy Overview](/help/privacy-overview/)). In local apps, **Restore clipboard after paste** under **Dictation Settings > Clipboard** puts your previous clipboard back after pasting, and leaves text on your clipboard with an alert if an app blocks paste. Read [History](/help/transcript-history/) and [Clipboard Preservation](/help/clipboard-preservation/) for the full controls.

If you'd like to compare local vs cloud AI polish details before choosing a provider, see [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) and [Using Your ChatGPT Plan](/help/using-your-chatgpt-plan-for-ai-polish/).

## Comparing offline Mac options

- **Built-in Apple Dictation:** On-device support depends on the language you pick in Keyboard settings, not every Mac model or language runs locally. It has no total length cap, though it stops after roughly 30 seconds of silence, and standard Dictation has no built-in custom dictionary (macOS's separate Voice Control handles up to 1,000 custom terms in supported languages), no snippets, and no one-hour hands-free mode.
- **Cloud-only subscription tools:** Upload voice audio to remote servers, so they stop working the moment Wi-Fi drops.
- **EnviousWispr:** Always transcribes on your Mac, adds local polish, custom words, snippets, and one-hour hands-free recording, and ships free with no account.

See [EnviousWispr vs Apple Dictation](/compare/apple-dictation/) or [compare dictation tools](/compare/).

## Pre-flight offline checklist

1. Install from the [download section](/#download) or run `brew install --cask enviouswispr`, and finish **Microphone** and **Accessibility** setup.
2. Confirm your speech model and on-Mac AI polisher (**EG-1**, **S1-mini**, **Apple Intelligence** on macOS 26+, or a downloaded **Ollama** model not under **Runs on Ollama's servers**) finished downloading. See [Using Ollama for Fully Offline AI Polish](/help/using-ollama-for-fully-offline-ai-polish/).
3. Check free disk space and pre-download **Speaker labels** (two ~199 MB downloads) if you plan to use **EnviousMeet** or **Transcribe a File** mid-flight.
4. Flip on Airplane Mode and dictate one test sentence into Notes before you pack up.

For first-time setup steps, start with our [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/), read [why audio stays local](/why-offline/), or inspect [what happens with cloud AI polish](/blog/cloud-ai-polish-not-stored/).

## Frequently asked questions

### Does macOS have a built-in offline dictation option?

Yes, though Apple Dictation's on-device support depends on the language you choose in Keyboard settings. It stops after roughly 30 seconds of silence and has no built-in custom dictionary or snippets. EnviousWispr always transcribes on your Mac and keeps local polish offline too.

### Can EnviousWispr really work without an internet connection?

Yes, once your chosen models finish downloading. All four speech models, basic cleanup, **EG-1**, **Apple Intelligence** (on macOS 26+ when turned on), **S1-mini**, and downloaded **Ollama** models all work offline. OpenAI, Gemini, Claude, and hosted Ollama models require internet.

### What happens if I dictate offline while a cloud polisher is selected?

EnviousWispr still captures audio and transcribes locally on your Mac. When cloud polish cannot reach the provider, it drops back to the basic cleanup text from right before AI polish so you never lose your words.

### How do I tell if my Ollama model works offline?

Check which section you picked it from under **AI Polish**. Models you pulled to your Mac work offline with no sign-in. Models listed under **Runs on Ollama's servers** are hosted online, need an Ollama sign-in, and stop running without internet.
