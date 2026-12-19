---
title: "Getting Started with EnviousWispr in Under 2 Minutes"
description: "Install EnviousWispr on your Mac, grant permissions, record your first dictation, and tune AI polish, dictionary, and hands-free mode."
topic: getting-started
pubDate: 2026-03-11
updatedDate: 2026-12-19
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
    answer: "No. EnviousWispr works out of the box with local speech recognition and local cleanup or on-device AI polish. There is no account, trial, or subscription. You can optionally add an OpenAI, Gemini, or Claude API key under AI Polish for cloud text cleanup."
  - question: "Which permissions does EnviousWispr request, and why?"
    answer: "Microphone access lets EnviousWispr capture your voice locally. Accessibility access lets standalone modifier keybinds like Right Option start recording and lets EnviousWispr paste text into apps. Automation access is optional and prompted only if direct and Cmd+V paste routes fail."
  - question: "Can EnviousWispr run on Intel Macs or older macOS versions?"
    answer: "EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or newer; Intel Macs are not supported. Built-in Apple Dictation works on Intel Macs, and EnviousWispr also offers a separate free Android app for Android 13+ phones."
  - question: "Will EnviousWispr work in my favorite app?"
    answer: "Yes, in any text field that accepts pasted text, including Slack, Mail, Gmail, VS Code, Cursor, Notion, Google Docs, Terminal, and browsers. If an app blocks automatic paste, EnviousWispr copies your text to the clipboard and notifies you."
  - question: "How do I uninstall EnviousWispr?"
    answer: "Move EnviousWispr from Applications to the Trash, and delete ~/Library/Application Support/EnviousWispr if you want to remove local history, custom words, and downloaded models."
---

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs (M1 or later, macOS 14 Sonoma or later; Intel Macs are not supported). Hold a keybind, speak, and release to paste cleaned text into any app, with no account, subscription, or API key. There is also a separate free [Android app](/android/) on Google Play.

Here is how to go from download to your first dictation in under two minutes.

## Step 1: Install EnviousWispr

- **Direct download:** Grab the `.dmg` from the [download section](/#download), open it, and drag **EnviousWispr** into **Applications**.
- **Homebrew:** Run `brew install --cask enviouswispr` in Terminal.

Launch EnviousWispr from **Applications** rather than the disk image so update checks work cleanly.

## Step 2: Setup and permissions

On first launch, EnviousWispr downloads its default speech engine (Parakeet Ultra) and prepares on-device AI polish. If the polish download takes a moment, click **Skip ahead** to test the practice box while it finishes in the background.

Grant two macOS permissions during setup:

1. **Microphone:** Click **Allow** so EnviousWispr can record locally. Audio never leaves your Mac. If you declined earlier, enable it in **System Settings > Privacy & Security > Microphone**.
2. **Accessibility:** Required for standalone modifier keybinds (Right Option by default) and pasting text into apps. Enable it in **System Settings > Privacy & Security > Accessibility**.

An optional **Automation** (System Events) prompt appears only if an app refuses direct insertion and Cmd+V, triggering the script fallback.

## Step 3: Hold, speak, and release

Click into any text box and run the core loop:

1. **Hold** your recording keybind (Right Option by default, editable under **Keybinds** > **Recording**).
2. **Speak** naturally without worrying about filler words.
3. **Release** the keybind.

**What you say:**
> hey I wanted to test this out so um basically I need to send an email to the team about the project timeline and let them know we're pushing the deadline back by a week because the design review took longer than expected

**What gets pasted:**
> I wanted to test this out. I need to send an email to the team about the project timeline and let them know we're pushing the deadline back by one week because the design review took longer than expected.

Transcription finishes in under a second on Apple Silicon for short clips; optional AI polish runs afterward and adds time that scales with length. EnviousWispr restores your previous clipboard automatically, or copies to clipboard and alerts you if an app blocks paste.

## Step 4: Customize when ready (optional)

- **Speech engines (Dictation Settings > Engine):** **Fast** (Parakeet Ultra) covers 25 European languages by default. A second engine, All Languages, covers 99+ languages. That second option runs Whisper Large v3 Turbo (~886 MB download). Turn off **Auto-detect language** to lock a language or choose **English (UK)** for British spelling.
- **AI Polish (Settings > AI Polish):** Apple Intelligence starts selected and requires macOS 26+ with Apple Intelligence switched on (on macOS 14 or 15, dictation skips to local filler removal and number formatting). For on-Mac AI polish on macOS 14+, choose **EG-1** ([three sizes](/blog/meet-the-new-eg-1-three-sizes/)) or **S1-mini** (~484 MB). You can also pick a downloaded **Ollama** model locally, an Ollama hosted model (sent to Ollama's servers), or an **OpenAI**, **Gemini**, or **Claude** API key, or turn **Enable AI Polish** off. Read [how cloud polish works](/blog/cloud-ai-polish-not-stored/) before using a cloud key.
- **Dictionary & Snippets:** Fix a misheard word in pasted text so the **Self-Learning Dictionary** saves it locally under **Dictionary** > **Your Words**, highlight any word and press Control Shift W, or set up **Snippets** (`backslash` plus your trigger, with `{{date}}`, `{{time}}`, and `{{clipboard}}`).
- **Hands-free recording:** Double-press your keybind, or press **Space** while holding a standalone modifier key, to lock recording up to one hour. Press once to finish, or press Escape to cancel (**Escape Recovery** keeps canceled takes for 24 hours).

## Quick troubleshooting

- **Paste is not working:** Check **System Settings > Privacy & Security > Accessibility**. After an update, remove EnviousWispr with the minus button and add it back with plus. For VMs or screen sharing, check **Remote desktop paste** under **Dictation Settings** > **Clipboard**.
- **First word gets cut off:** On your very first dictation after launch, pause a beat after holding the keybind. EnviousWispr keeps a half-second pre-roll buffer only while the microphone stays awake from a recent dictation; raise **Microphone readiness** under **Dictation Settings** > **Microphone** to **60 sec** or **Always** to keep it warm longer.
- **No audio captured:** Confirm Microphone permission and verify the input device under **Dictation Settings** > **Microphone**.

Next, check our [offline dictation guide](/blog/macos-dictation-offline-private/) or [compare dictation tools](/compare/).

## Frequently asked questions

### Do I need an account or API key to use EnviousWispr?

No. EnviousWispr works out of the box with local speech recognition and local cleanup or on-device AI polish. There is no account, trial, or subscription. You can optionally add an OpenAI, Gemini, or Claude API key under **AI Polish** for cloud text cleanup.

### Which permissions does EnviousWispr request, and why?

Microphone access lets EnviousWispr capture your voice locally. Accessibility access lets standalone modifier keybinds like Right Option start recording and lets EnviousWispr paste text into apps. Automation access is optional and prompted only if direct and Cmd+V paste routes fail.

### Can EnviousWispr run on Intel Macs or older macOS versions?

EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or newer; Intel Macs are not supported. Built-in Apple Dictation works on Intel Macs, and EnviousWispr also offers a separate free [Android app](/android/) for Android 13+ phones.

### Will EnviousWispr work in my favorite app?

Yes, in any text field that accepts pasted text, including Slack, Mail, Gmail, VS Code, Cursor, Notion, Google Docs, Terminal, and browsers. If an app blocks automatic paste, EnviousWispr copies your text to the clipboard and notifies you.

### How do I uninstall EnviousWispr?

Move EnviousWispr from **Applications** to the Trash, and delete `~/Library/Application Support/EnviousWispr` if you want to remove local history, custom words, and downloaded models.
