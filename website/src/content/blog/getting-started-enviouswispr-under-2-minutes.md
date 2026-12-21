---
title: "Getting Started With EnviousWispr on Mac"
description: "Install EnviousWispr on Apple Silicon, grant permissions, record your first dictation, and tune AI polish, dictionary learning, and hands-free mode."
topic: getting-started
pubDate: 2026-03-11
updatedDate: 2026-12-21
tags: ["getting-started", "tutorial", "setup", "dictation"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "enviouswispr setup"
  - "install enviouswispr mac"
  - "brew install enviouswispr"
  - "mac dictation setup"
  - "getting started enviouswispr"
faqs:
  - question: "Do I need an account or API key to use EnviousWispr?"
    answer: "No. EnviousWispr works out of the box with local speech recognition and local cleanup or on-device AI polish. There is no account, trial, or subscription. You can optionally add an OpenAI, Gemini, or Claude API key, or sign in to a hosted Ollama model, under AI Polish."
  - question: "Which permissions does EnviousWispr request, and why?"
    answer: "Microphone access lets EnviousWispr capture your voice locally. Accessibility access lets standalone modifier keybinds like Right Option start recording and lets EnviousWispr paste text into apps. Automation access is optional and prompted only if direct and Cmd+V paste routes fail."
  - question: "Can EnviousWispr run on Intel Macs or older macOS versions?"
    answer: "EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or newer; Intel Macs are not supported. Built-in Apple Dictation works on Intel Macs, and EnviousWispr also offers a separate free Android app for Android 13+ phones."
  - question: "Will EnviousWispr work in my favorite app?"
    answer: "EnviousWispr targets the field where your cursor was when recording started, across native apps, browsers, Slack, VS Code, Notion, and Terminal. If paste is blocked or the window closed, it copies your text and alerts you, though some apps do not confirm missed pastes."
  - question: "How do I uninstall EnviousWispr?"
    answer: "Move EnviousWispr from Applications to the Trash, and delete ~/Library/Application Support/EnviousWispr if you want to remove local history, custom words, and downloaded models."
---

Setting up a dictation app should not mean creating an account, picking a plan, or entering a credit card before you speak a single sentence.

EnviousWispr is a free, open-source dictation app for Mac. It runs on Apple Silicon Macs, M1 or later, with macOS 14 Sonoma or newer. Intel Macs are not supported. There is also a separate free [Android app](/android/) on Google Play.

Here is how to install it and record your first dictation.

## Step 1: Install EnviousWispr

Pick whichever install method you prefer:

- **Direct download:** Grab the `.dmg` from the [download section](/#download), open it, and drag **EnviousWispr** into **Applications**.
- **Homebrew:** Run `brew install --cask enviouswispr` in Terminal.

Open EnviousWispr from **Applications** rather than the disk image so update checks work cleanly.

## Step 2: Setup and permissions

On first launch, EnviousWispr picks starting models based on your dictation language and your Mac's memory:

- **Speech model:** Setup recommends one of four for your language and your Mac: usually Parakeet Ultra for English and supported European languages, Cohere Large or Cohere Small for languages such as Japanese, Korean or Chinese, or Whisper Large v3 Turbo for wider coverage. It then downloads the model you choose.
- **AI Polish:** Setup preselects an **EG-1** size tuned for your Mac's memory and language. If you run macOS 26 or later with Apple Intelligence turned on, you can choose **Apple Intelligence** during setup instead.

Download time varies with your connection speed and chosen model. If **EG-1** is still downloading on the **Almost ready** screen, click **Skip ahead** to test the practice box while it finishes in the background.

Grant two macOS permissions when asked:

1. **Microphone:** Click **Allow** so EnviousWispr can record locally. Voice audio never leaves your Mac. If you skipped it earlier, enable it in **System Settings > Privacy & Security > Microphone**.
2. **Accessibility:** Needed for a modifier key used on its own, like Right Option, and to insert text into apps. In Setup, click **Open Settings** under **Accessibility** (**Open again** if shown). The System Settings steps differ by macOS version. See the [Accessibility help article](/help/accessibility-permission-not-working/) for the steps.

An optional **Automation** prompt for System Events appears only if an app refuses direct insertion and `Cmd+V`.

## Step 3: Hold, speak, and release

Click into a text box, then try your first take:

1. **Hold** Right Option, or set another key under **Keybinds** > **Recording**.
2. **Speak** naturally without pausing to clean up filler words.
3. **Release** the keybind.

**What you say:**
> hey I wanted to test this out so um basically I need to send an email to the team about the project timeline and let them know we're pushing the deadline back by a week because the design review took longer than expected

**What gets pasted:**
> I wanted to test this out. I need to send an email to the team about the project timeline and let them know we're pushing the deadline back by one week because the design review took longer than expected.

For short dictations on Apple Silicon, transcription finishes in under a second. Optional AI polish runs afterward and adds time that scales with length.

EnviousWispr delivers text to the window and text box where your cursor sat when recording began. For a successful clipboard paste into a local app, **Restore clipboard after paste** normally puts your previous clipboard back. EnviousWispr leaves the dictation on your Mac clipboard after pasting into a recognized remote screen. If that window closed or an app refuses paste, EnviousWispr leaves your text on the clipboard and alerts you. A few apps do not let it verify whether a paste landed.

## Step 4: Customize when ready

- **Speech models:** Under **Dictation Settings** > **Engine**, Parakeet Ultra handles 25 European languages, Cohere Large and Cohere Small handle 14, and Whisper covers 99+ languages as an ~886 MB download. Use the **Spoken language** row to set one language or choose **English (UK)** for British spelling.
- **AI Polish:** Under **AI Polish**, **EG-1** ([three sizes](/blog/meet-the-new-eg-1-three-sizes/)) and **S1-mini** (~484 MB) run locally on macOS 14+. **Apple Intelligence** runs locally on macOS 26+ when Apple Intelligence is turned on in System Settings. Choosing Apple Intelligence on macOS 14 or 15 skips AI polish and runs local filler cleanup and formatting.
- **Ollama and cloud APIs:** Pick a downloaded **Ollama** model locally, an Ollama hosted model with Ollama sign-in, or an **OpenAI**, **Gemini**, or **Claude** API key. You can also turn **Enable AI Polish** off. Read [how cloud polish works](/blog/cloud-ai-polish-not-stored/) before adding a cloud provider.
- **Dictionary & Snippets:** Fixing a misheard word in a supported field can teach **Self-Learning Dictionary** under **Dictionary** > **Your Words**. Highlighting a readable word and pressing **Control Shift W** opens the **Quick Add** confirmation panel. Set up **Snippets** (`backslash` plus a trigger) for `{{date}}`, `{{time}}`, and `{{clipboard}}` fill-ins.
- **Hands-free recording:** Double-press your keybind, or press Space while holding a standalone modifier key, to lock recording for up to one hour. Press once to finish. Press your cancel keybind to stop without pasting; when **Escape Recovery** is on, EnviousWispr keeps the resulting text in **History** for 24 hours.
- **Recordings in History:** During capture, an encrypted backup protects your audio on your Mac until text saves, when deletion is requested. By default, **Save dictation recordings** also keeps a local playback clip in **History** alongside finished transcripts. Adjust retention or switch recordings off under **App Settings** > **Recordings**.

## Quick troubleshooting

- **Paste is not working:** Open **App Settings** > **Permissions** in EnviousWispr and check the **Accessibility** row. The [Accessibility help article](/help/accessibility-permission-not-working/) explains what each state means. For VMs or third-party remote desktop apps, check **Remote desktop paste** under **Dictation Settings** > **Clipboard**. In Apple Screen Sharing, turn on **Edit** > **Use Shared Clipboard**.
- **First word gets cut off:** On your first dictation after launch, pause a beat after holding the key. EnviousWispr keeps a half-second pre-roll buffer only while the mic stays awake from a recent dictation. Raise **Microphone readiness** under **Dictation Settings** > **Microphone** to **60 sec** or **Always** to keep it warm longer.
- **No audio captured:** Confirm Microphone permission and check your input device under **Dictation Settings** > **Microphone**.

Next, read our [offline dictation guide](/blog/macos-dictation-offline-private/) or [compare dictation tools](/compare/).

## Frequently asked questions

### Do I need an account or API key to use EnviousWispr?

No. EnviousWispr works out of the box with local speech recognition and local cleanup or on-device AI polish. There is no account, trial, or subscription. You can optionally add an OpenAI, Gemini, or Claude API key, or sign in to a hosted Ollama model, under **AI Polish**.

### Which permissions does EnviousWispr request, and why?

Microphone access lets EnviousWispr capture your voice locally. Accessibility access lets standalone modifier keybinds like Right Option start recording and lets EnviousWispr paste text into apps. Automation access is optional and prompted only if direct and `Cmd+V` paste routes fail.

### Can EnviousWispr run on Intel Macs or older macOS versions?

EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or newer; Intel Macs are not supported. Built-in Apple Dictation works on Intel Macs, and EnviousWispr also offers a separate free [Android app](/android/) for Android 13+ phones.

### Will EnviousWispr work in my favorite app?

EnviousWispr targets the field where your cursor was when recording started, across native apps, browsers, Slack, VS Code, Notion, and Terminal. If paste is blocked or the window closed, it copies your text and alerts you, though some apps do not confirm missed pastes.

### How do I uninstall EnviousWispr?

Move EnviousWispr from **Applications** to the Trash, and delete `~/Library/Application Support/EnviousWispr` if you want to remove local history, custom words, and downloaded models.
