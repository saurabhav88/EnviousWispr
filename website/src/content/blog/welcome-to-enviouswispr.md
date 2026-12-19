---
title: "EnviousWispr: Free, Private Dictation for Mac"
description: "EnviousWispr is a free, open-source dictation app for Apple Silicon Macs with local speech recognition, on-device AI polish, meeting notes, and a separate Android app."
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

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs (M1 or later, macOS 14 Sonoma or later; Intel Macs are not supported). Hold a keybind, speak, and release: your voice becomes cleaned text on your Mac and pastes into whichever app has focus. There is no account, no subscription, and no trial period. A separate free [EnviousWispr for Android](/android/) app is also available on Google Play for Android 13+ phones.

Most dictation tools upload microphone recordings to remote servers. EnviousWispr runs speech recognition on your Mac, so your audio never leaves your device.

## How local dictation works

1. **Record.** Hold your recording keybind (Right Option by default, customizable under **Keybinds** > **Recording**), speak naturally, and release. Double-press, or press Space while holding a standalone modifier key, to lock hands-free recording for up to an hour. While the microphone stays awake from a recent dictation, a half-second pre-roll buffer keeps the start of your speech.
2. **Transcribe.** Speech recognition runs locally on Apple Silicon. The default **Fast** engine (Parakeet Ultra) handles 25 European languages with sub-second transcription. A secondary engine covers 99+ languages. That second engine, **All Languages** (Whisper Large v3 Turbo), runs on your Mac's GPU, and either engine writes British spelling when you choose **English (UK)** with auto-detect off.
3. **Clean up and polish.** Filler removal, number and date formatting, and custom words run locally in deterministic code (matching 99.7% of 2,064 English formatting test cases in [how we test EnviousWispr](/help/how-we-test-enviouswispr/)). Optional AI polish tidies grammar, paragraphs, and spoken lists afterward, adding time that scales with length.
4. **Paste.** Text inserts into your focused app (Slack, Mail, VS Code, Notion, Terminal, browsers, or remote desktops with **Remote desktop paste** under **Dictation Settings** > **Clipboard**) while restoring your previous clipboard. If an app blocks paste, EnviousWispr copies the result and alerts you.

**What you say:**
> hey just wanted to follow up on the design review from this morning um the team agreed to go with the simplified navigation and we're cutting the sidebar for now Alex is going to update the mockups by Thursday and I'll schedule a final review for Friday afternoon

**What gets pasted:**
> Following up on this morning's design review. The team agreed to go with simplified navigation; the sidebar is cut for now. Alex will update the mockups by Thursday, and I'll schedule a final review for Friday afternoon.

## AI polish: on your Mac or with your own key

Under **AI Polish**, choose where text rewriting runs:

- **On this Mac:** **EG-1** (our own free on-device model for macOS 14+ in [three sizes: EG-1, EG-1 Mini, and EG-1 Micro](/blog/meet-the-new-eg-1-three-sizes/)), **Apple Intelligence** (free and built into macOS 26+ when enabled), and **S1-mini** (~484 MB download for macOS 14+ with tone, structure, and context settings).
- **Ollama:** Models downloaded to your Mac run locally and free. Ollama also lists hosted models separately under **Runs on Ollama's servers**, which send text to Ollama, require sign-in, and may need a paid plan.
- **Cloud APIs (opt-in):** **OpenAI**, **Gemini**, or **Claude** with your own API key. Text travels directly from your Mac to that provider while audio stays local. You can also turn **Enable AI Polish** off and keep deterministic cleanup alone.

## Built-in tools in v2.6.3

- **Self-Learning Dictionary.** Edit a misheard word in pasted text and a local check saves it to **Dictionary** > **Your Words**. Add Vocabulary Packs, sync Contacts, or highlight a word and press Control Shift W.
- **Snippets.** Say a keyword (`backslash` by default) plus a trigger to paste saved blocks or dynamic `{{date}}`, `{{time}}`, and `{{clipboard}}` fill-ins.
- **EnviousMeet (Beta, for Mac).** Record calls and in-person meetings with no bot joining the call: audio and transcript stay on your Mac, free and open source, inside the dictation app you already use. It captures your mic and system call sound (macOS 14.2+), follows mute status in Zoom, Teams, and Google Meet in Chrome or Safari, shows live words and speaker labels, exports M4A audio and SRT or WebVTT subtitles, and summarizes on your Mac via **EG-M** (16 GB+ memory), Apple Intelligence (macOS 26+), or a downloaded Ollama model (or your cloud model choice). Always tell participants and get consent where required by law. See the [EnviousMeet page](/meetings/).
- **Transcribe a File.** Drag audio or video files into **Transcribe a File**, or use **Share** > **Transcribe with EnviousWispr** in Finder or Voice Memos, for local transcription, speaker labels, and SRT or WebVTT subtitles.
- **Record and translate.** Set an optional translation keybind under **Keybinds** > **Recording** to translate dictations into 100 languages with OpenAI, Gemini, Claude, or an eligible Ollama hosted model (greyed out when a local AI Polish model is active; your normal keybind never translates).

## Privacy and real-world checks

During recording, EnviousWispr keeps an encrypted audio backup on your Mac and requests deletion once text is saved. Finished transcripts stay in **History** on your Mac until deleted. Anonymous usage and crash data contain no audio or dictated words and can be disabled under **App Settings** > **Privacy**. See our [privacy overview](/help/privacy-overview/) and [on-device vs cloud guide](/blog/on-device-vs-cloud-dictation-privacy/).

In an independent seven-app test on an M2 MacBook Pro by the Mostly Mac YouTube channel, EnviousWispr tied for first overall (8.5/10) and was the only app to get dictated app names right. Compare options in [our dictation comparisons](/compare/).

Download the `.dmg` from the [download section](/#download) or run `brew install --cask enviouswispr`, follow our [setup guide](/blog/getting-started-enviouswispr-under-2-minutes/), or browse the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).
