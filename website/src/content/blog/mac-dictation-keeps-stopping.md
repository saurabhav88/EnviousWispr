---
title: "Why Mac Dictation Keeps Stopping (and How to Fix It)"
description: "Why built-in Apple Dictation stops when you pause, how to check your macOS settings, and how to dictate longer drafts for up to an hour."
topic: tips-troubleshooting
pubDate: 2026-06-06
updatedDate: 2026-12-25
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
    answer: "Built-in Apple Dictation turns off after roughly 30 seconds of silence. It's waiting for speech, not capping how long you can talk. If it quits while you're still speaking, check your mic selection, room noise, and network rules in macOS Dictation settings."
  - question: "How do I stop Apple Dictation from ending when I pause?"
    answer: "Keep pauses under 30 seconds, because macOS Dictation has no setting to extend that silence timeout. If dictation drops on shorter pauses, check which microphone is selected under System Settings > Keyboard > Dictation."
  - question: "How can I dictate long passages on a Mac without cutting out?"
    answer: "EnviousWispr is a free, open-source dictation app for Apple Silicon Macs running macOS 14 or newer, with hands-free sessions up to one hour. Stop recording on silence ships off by default, so thinking pauses don't end your take, and your audio stays on your Mac."
  - question: "Does fixing this cost anything?"
    answer: "Changing built-in macOS Dictation settings is free, and EnviousWispr is free to download with no account or subscription."
---

You're halfway through explaining an idea, pause for a moment to find the next sentence, and the macOS microphone indicator vanishes. The text stops arriving, and you have to trigger dictation all over again to finish one paragraph.

When built-in Mac dictation keeps cutting out, it's usually hitting the 30-second silence timeout during a pause or losing your mic input while you talk.

## Why Apple Dictation stops

Built-in Apple Dictation stops after roughly 30 seconds without detected speech. As [Apple's Mac Dictation guide](https://support.apple.com/guide/mac-help/use-dictation-mh40584/mac) explains, you can speak continuously for as long as you want; the cutoff only triggers when macOS hears silence for half a minute.

If it drops mid-sentence or during brief pauses instead, follow [Apple's troubleshooting guide](https://support.apple.com/guide/mac-help/if-dictation-on-mac-doesnt-work-as-expected-mchlc480652b/mac) and check **System Settings > Keyboard > Dictation**. Switch your microphone away from **Automatic** so macOS stops jumping between inputs, move closer to the mic or cut fan noise, verify whether your language needs an internet connection, and toggle Dictation off and back on if listening stalls.

Because macOS doesn't offer a setting to lengthen that 30-second silence window, keeping pauses short is the only built-in workaround.

## Dictating longer drafts with room to think

If you dictate emails, specs, or longer notes where you need time to think between sentences, [EnviousWispr](/#download) is a free, open-source dictation app for Apple Silicon Macs (macOS 14 or later) that leaves the mic open while you pause.

- **Thinking pauses stay open:** Under **Dictation Settings** > **Engine**, **Stop recording on silence** is off by default (if you turn it on later, **Pause duration** ranges from 0.5 to 5 seconds). In **Push to Talk** mode, double-press your keybind within half a second, or hold a standalone modifier key such as Right Option (with Caps Lock off, no other modifier held, and Secure Input off) and press Space to lock hands-free mode. Press your keybind once when you're ready to finish and paste. (In **Toggle** mode, one press starts and one press stops.) See [Hands-Free Mode](/help/hands-free-mode-long-dictation/) and [Auto-Stop](/help/voice-activity-detection-and-auto-stop/).
- **One-hour session cap:** A single recording can run up to 60 minutes. EnviousWispr warns you one minute before the hour ends, then stops automatically and transcribes everything you said.
- **Cancelled takes aren't lost:** **Escape Recovery** is on by default, so pressing your cancel keybind (Escape by default) keeps the finished text in **History** for 24 hours without saving audio. You can click **Undo** on the **Dictation cancelled** notice, or choose **Keep** or **Paste** in History. See [Escape Recovery](/help/escape-recovery/).
- **Catching the start of a sentence:** While the mic stays awake from a recent take, EnviousWispr keeps half a second of audio from right before you pressed the key. On your first dictation after opening the app, a long break, or switching to a Bluetooth headset, pause a beat after pressing the key, or raise **Microphone readiness** under **Dictation Settings** > **Microphone** from **30 sec** to **60 sec** or **Always**. See [First Word Gets Cut Off](/help/first-word-gets-cut-off/).

## What happens to your audio and text

All four local speech models (**Parakeet Ultra**, **Cohere Large**, **Cohere Small**, and **Whisper**) run on your Mac, so your voice audio never leaves your device. By default, **Save new dictation audio** is on under **App Settings** > **Recordings** so playback clips stay locally in **History** until you delete them or change retention. On-device AI polish with **EG-1** (**EG-1**, **EG-1 Mini**, and **EG-1 Micro**, EnviousWispr's own free cleanup models under the EG-1 Community Model License, scoring **96.8%**, **95.6%**, and **92.4%** on our 1,462-case English [public cleanup benchmarks](/benchmarks/)) keeps your text on your Mac too alongside **S1-mini**, **Apple Intelligence** on macOS 26+, or downloaded **Ollama** models; you can also turn AI Polish off for basic cleanup alone, or send text only (never audio) to a cloud provider you choose. Read [Privacy Overview](/help/privacy-overview/), [History](/help/transcript-history/), [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/), and [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) for full details.

When you're ready to try longer takes, [download EnviousWispr free](/#download) (or run `brew install --cask enviouswispr`), follow the [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/), or see how it stacks up in [EnviousWispr vs Apple Dictation](/compare/apple-dictation/).

## Frequently asked questions

### Why does Mac dictation stop after about 30 seconds?

Built-in Apple Dictation turns off after roughly 30 seconds of silence. It's waiting for speech, not capping how long you can talk. If it quits while you're still speaking, check your mic selection, room noise, and network rules in macOS Dictation settings.

### How do I stop Apple Dictation from ending when I pause?

Keep pauses under 30 seconds, because macOS Dictation has no setting to extend that silence timeout. If dictation drops on shorter pauses, check which microphone is selected under **System Settings > Keyboard > Dictation**.

### How can I dictate long passages on a Mac without cutting out?

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs running macOS 14 or newer, with hands-free sessions up to one hour. **Stop recording on silence** ships off by default, so thinking pauses don't end your take, and your audio stays on your Mac.

### Does fixing this cost anything?

Changing built-in macOS Dictation settings is free, and EnviousWispr is free to download with no account or subscription.
