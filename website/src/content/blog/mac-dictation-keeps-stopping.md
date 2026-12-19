---
title: "Why Mac Dictation Keeps Stopping (and How to Fix It)"
description: "Why Apple Dictation cuts off when you pause or while talking, how to fix built-in settings, and how to dictate long passages without timeouts."
topic: tips-troubleshooting
pubDate: 2026-06-06
updatedDate: 2026-12-19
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
    answer: "EnviousWispr is a free, open-source dictation app for Apple Silicon Macs (M1+, macOS 14+) with hands-free recording up to one hour. Stop recording on silence ships off by default, so thinking pauses do not end your session, and audio stays on your Mac."
  - question: "Does fixing this cost anything?"
    answer: "Changing built-in macOS Dictation settings is free, and EnviousWispr is free to download with no account or subscription."
---

You are halfway through a paragraph, pause to think about the next sentence, and the macOS microphone indicator vanishes. The text stops arriving, and you have to trigger dictation again to finish one thought.

When built-in Mac dictation keeps stopping, the problem comes down to either a silence timeout when you pause or a microphone input issue while you speak.

## Why Apple Dictation stops

Built-in Apple Dictation can stop after roughly 30 seconds without detected speech. That is an inactivity timeout, not a hard limit on total speaking time: [Apple's Mac Dictation guide](https://support.apple.com/guide/mac-help/use-dictation-mh40584/mac) notes you can dictate text of any length while speaking continuously.

If built-in dictation cuts out mid-sentence or during brief pauses, check [Apple's troubleshooting guide](https://support.apple.com/guide/mac-help/if-dictation-on-mac-doesnt-work-as-expected-mchlc480652b/mac) and review four items under **System Settings > Keyboard > Dictation**:

- **Microphone source:** Switch away from Automatic and select your actual microphone so macOS stops hopping between inputs.
- **Background noise:** Move closer to the mic or cut fan and room noise so macOS separates speech from silence.
- **Connection requirements:** Check whether your chosen language needs an active internet connection in macOS Dictation settings.
- **Stalled service:** Toggle Dictation off and back on if listening fails to start.

Because macOS offers no setting to extend that 30-second silence timeout, keeping thinking pauses shorter is the only built-in workaround.

## Dictating long passages without pause timeouts

If you dictate emails, docs, or longer drafts and need room to pause and think, [EnviousWispr](/#download) removes that cutoff. EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs (M1 or later, macOS 14 Sonoma or later; no Intel support), with a separate free [Android app](/android/).

- **Pauses stay open by default:** Under **Dictation Settings** > **Engine**, **Stop recording on silence** ships off. Double-press your keybind (or hold a standalone modifier key and press **Space**) to lock hands-free mode, pause as long as you need, and press once to finish. Press Escape to cancel (**Escape Recovery** saves canceled recordings for 24 hours).
- **One-hour recordings:** A single session can run up to 60 minutes, with a one-minute warning before the limit.
- **Pre-roll while the mic stays awake:** A half-second pre-roll buffer captures early syllables only while the microphone remains awake from a recent dictation (**Microphone readiness** under **Dictation Settings** > **Microphone**, 30 seconds by default, or set to **60 sec** or **Always**). On your first dictation after launch or a break, pause a beat after pressing the key.
- **Local audio:** Speech engines (**Fast** for 25 European languages, **All Languages** for 99+ languages) run on your Mac. An encrypted backup protects audio during capture, and EnviousWispr requests its deletion once text saves.

**What you say:**
> hey can we push our one on one to thursday afternoon um something came up wednesday morning and I want to give the agenda the time it deserves I'll send over the doc tomorrow so you have a chance to look before we meet

**What gets pasted:**
> Hey, can we push our one-on-one to Thursday afternoon? Something came up Wednesday morning, and I want to give the agenda the time it deserves. I'll send over the doc tomorrow so you have a chance to look before we meet.

Optional local AI polish (**EG-1**, **Apple Intelligence** on macOS 26+, **S1-mini**, or a downloaded **Ollama** model) cleans punctuation and filler words, or you can turn **Enable AI Polish** off and keep fast deterministic cleanup. Check our [two-minute setup guide](/blog/getting-started-enviouswispr-under-2-minutes/) or [pipeline overview](/features/).

[Download EnviousWispr free](/#download) or install with `brew install --cask enviouswispr`. Compare [EnviousWispr vs Apple Dictation](/compare/apple-dictation/) or [browse all Mac dictation comparisons](/compare/).

## Frequently asked questions

### Why does Mac dictation stop after about 30 seconds?

Built-in Apple Dictation can stop after 30 seconds without detected speech. That is a silence timeout rather than a cap on speaking length. If it stops while you talk, check your microphone input, room noise, and connection requirements in macOS Dictation settings.

### How do I stop Apple Dictation from ending when I pause?

Keep pauses under 30 seconds, because macOS Dictation settings have no option to change that timeout. If dictation ends on shorter pauses, verify your selected microphone under **System Settings > Keyboard > Dictation**.

### How can I dictate long passages on a Mac without cutting out?

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs (M1+, macOS 14+) with hands-free recording up to one hour. **Stop recording on silence** ships off by default, so thinking pauses do not end your session, and audio stays on your Mac.

### Does fixing this cost anything?

Changing built-in macOS Dictation settings is free, and EnviousWispr is free to download with no account or subscription.
