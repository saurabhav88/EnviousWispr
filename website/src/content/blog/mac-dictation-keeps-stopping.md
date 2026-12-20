---
title: "Why Mac Dictation Keeps Stopping (and How to Fix It)"
description: "Why built-in Apple Dictation stops when you pause, how to check your macOS settings, and how to dictate longer drafts for up to an hour."
topic: tips-troubleshooting
pubDate: 2026-06-06
updatedDate: 2026-12-20
tags: ["dictation", "productivity", "macos", "troubleshooting"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "mac dictation keeps stopping"
  - "mac dictation stops after 30 seconds"
  - "mac dictation stops when i pause"
  - "macos dictation time limit"
  - "dictate long passages on mac"
faqs:
  - question: "Why does Mac dictation stop after about 30 seconds?"
    answer: "Built-in Apple Dictation can stop after 30 seconds without detected speech. That is a silence timeout rather than a cap on speaking length. If it stops while you talk, check your microphone input, room noise, and connection requirements in macOS Dictation settings."
  - question: "How do I stop Apple Dictation from ending when I pause?"
    answer: "Keep pauses under 30 seconds, because macOS Dictation settings have no option to change that timeout. If dictation ends on shorter pauses, verify your selected microphone under System Settings > Keyboard > Dictation."
  - question: "How can I dictate long passages on a Mac without cutting out?"
    answer: "EnviousWispr is a free, open-source dictation app for Apple Silicon Macs (M1+, macOS 14+) with hands-free recording up to one hour per session. Stop recording on silence ships off by default, so thinking pauses do not end your recording, and audio stays on your Mac."
  - question: "Does fixing this cost anything?"
    answer: "Changing built-in macOS Dictation settings is free, and EnviousWispr is free to download with no account or subscription."
---

You are halfway through explaining an idea, pause for a moment to find the next sentence, and the macOS microphone indicator vanishes. The text stops arriving, and you have to trigger dictation all over again to finish one paragraph.

When built-in Mac dictation keeps cutting out, the problem is usually either the 30-second silence timeout when you pause or a microphone input glitch while you talk.

## Why Apple Dictation stops

Built-in Apple Dictation stops after roughly 30 seconds without detected speech. That is an inactivity timeout, not a limit on total speaking time. As [Apple's Mac Dictation guide](https://support.apple.com/guide/mac-help/use-dictation-mh40584/mac) notes, you can dictate continuously as long as you keep speaking.

If built-in dictation stops mid-sentence or during brief pauses, review [Apple's troubleshooting guide](https://support.apple.com/guide/mac-help/if-dictation-on-mac-doesnt-work-as-expected-mchlc480652b/mac) and check four settings under **System Settings > Keyboard > Dictation**:

- **Microphone source:** Switch away from Automatic and select your actual microphone so macOS stops jumping between inputs.
- **Background noise:** Move closer to the mic or cut fan noise so macOS separates speech from room hum.
- **Connection requirements:** Check whether your chosen language requires an active internet connection.
- **Stalled service:** Toggle Dictation off and back on if listening fails to start.

Because macOS offers no setting to extend that 30-second silence timeout, keeping pauses short is the only built-in workaround.

## Dictating longer drafts with room to think

If you dictate emails, specs, or longer drafts where you pause to think, [EnviousWispr](/#download) removes that silence cutoff.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/).

Here is how it handles pauses and longer sessions:

- **Thinking pauses stay open:** Under **Dictation Settings** > **Engine**, **Stop recording on silence** ships off by default. Double-press your keybind, or hold a standalone modifier key and press Space, to lock hands-free mode. Pause as long as you need, then press your keybind once to finish and paste.
- **One-hour recording cap:** A single session runs up to 60 minutes. EnviousWispr warns you one minute before the hour ends, then stops cleanly and transcribes everything you said.
- **Accidental cancels are recoverable:** If **Escape Recovery** is on, pressing your cancel keybind keeps the resulting text in **History** for 24 hours. You can press **Undo** or choose **Keep** in History.
- **Waking up the mic:** When the mic stays awake from a recent dictation, a half-second pre-roll buffer catches early syllables. On your first dictation after launch or a break, pause a beat after pressing the key. You can also raise **Microphone readiness** under **Dictation Settings** > **Microphone** to **60 sec** or **Always**.

## What happens to your audio and text

Speech recognition runs on your Mac using Parakeet Ultra (25 European languages), Cohere Large or Cohere Small (14 languages), or Whisper Large v3 Turbo (99+ languages). Voice audio stays on your Mac.

During capture, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. Separately, **Save dictation recordings** is on by default so playback recordings stay in **History** until you delete them or change **App Settings** > **Recordings**.

**What you say:**
> hey can we push our one on one to thursday afternoon um something came up wednesday morning and I want to give the agenda the time it deserves I'll send over the doc tomorrow so you have a chance to look before we meet

**What gets pasted:**
> Hey, can we push our one-on-one to Thursday afternoon? Something came up Wednesday morning, and I want to give the agenda the time it deserves. I'll send over the doc tomorrow so you have a chance to look before we meet.

You can also run local AI polish with **EG-1**, **S1-mini**, or an **Ollama model downloaded to your Mac**. **Apple Intelligence** runs locally on macOS 26+ when turned on in System Settings, and older macOS skips to local cleanup. Hosted Ollama models (listed separately, requiring Ollama sign-in), OpenAI, Gemini, and Claude are opt-in cloud choices, or you can switch **Enable AI Polish** off.

Read our [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/), view the [pipeline overview](/features/), [download EnviousWispr free](/#download), or run `brew install --cask enviouswispr`. Compare [EnviousWispr vs Apple Dictation](/compare/apple-dictation/) or [browse Mac dictation comparisons](/compare/).

## Frequently asked questions

### Why does Mac dictation stop after about 30 seconds?

Built-in Apple Dictation can stop after 30 seconds without detected speech. That is a silence timeout rather than a cap on speaking length. If it stops while you talk, check your microphone input, room noise, and connection requirements in macOS Dictation settings.

### How do I stop Apple Dictation from ending when I pause?

Keep pauses under 30 seconds, because macOS Dictation settings have no option to change that timeout. If dictation ends on shorter pauses, verify your selected microphone under **System Settings > Keyboard > Dictation**.

### How can I dictate long passages on a Mac without cutting out?

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs (M1+, macOS 14+) with hands-free recording up to one hour per session. **Stop recording on silence** ships off by default, so thinking pauses do not end your recording, and audio stays on your Mac.

### Does fixing this cost anything?

Changing built-in macOS Dictation settings is free, and EnviousWispr is free to download with no account or subscription.
