---
title: "Getting Started With EnviousWispr on Mac"
description: "Install EnviousWispr on Apple Silicon, grant permissions, record your first dictation, and tune AI polish, dictionary learning, and hands-free mode."
topic: getting-started
pubDate: 2026-03-11
updatedDate: 2026-12-25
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
    answer: "No. EnviousWispr works right away with local speech recognition and basic cleanup or on-device AI polish, with no account, trial, or subscription. Under AI Polish, you can also sign in with a ChatGPT Plus or Pro plan, add an OpenAI, Gemini, or Claude API key, or sign in to a hosted Ollama model."
  - question: "Which permissions does EnviousWispr request, and why?"
    answer: "Microphone access lets EnviousWispr record your voice locally on your Mac. Accessibility access lets standalone modifier keybinds like Right Option start recording and lets EnviousWispr paste text into apps. Automation access is optional and only appears if direct and Cmd+V paste routes fail."
  - question: "Can EnviousWispr run on Intel Macs or older macOS versions?"
    answer: "EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or newer; Intel Macs are not supported. Built-in Apple Dictation works on Intel Macs, and there is also a separate free Android app on Google Play for Android 13+ phones that lets you keep your own keyboard and includes EG-1 Micro, Cohere Small, Self-Learning Dictionary, and Snippets."
  - question: "Will EnviousWispr work in my favorite app?"
    answer: "EnviousWispr pastes into the text field where your cursor was when recording started, across native apps, browsers, Slack, VS Code, Notion, and Terminal. If paste is blocked or the window closed, it leaves your text on the clipboard and alerts you, so you can press Control Command V or check History."
  - question: "How do I uninstall EnviousWispr?"
    answer: "Quit EnviousWispr, drag it from Applications to the Trash, and delete ~/Library/Application Support/EnviousWispr if you want to remove local history, custom words, and downloaded models. See our uninstall guide for removing preferences and Keychain items too."
---

Open a new dictation app and you usually hit a wall of sign-up screens, pricing tiers, and card prompts before you get to speak a word. EnviousWispr skips all of that. It is a free, open-source (GPLv3) dictation app for Apple Silicon Macs on macOS 14 Sonoma or later, with a separate free [Android app](/android/) on Google Play that lets you keep your existing keyboard and brings **EG-1 Micro** cleanup, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** ([compare Android offline voice-to-text apps](/compare/best-offline-voice-to-text-android/)). Hold a key, talk, let go, and clean text lands straight where your cursor sits.

## 1. Install EnviousWispr

Pick whichever install method suits you:

- **Direct download:** Grab the `.dmg` from the [download section](/#download), open it, and drag **EnviousWispr** into **Applications**.
- **Homebrew:** Run `brew install --cask enviouswispr` in Terminal.

Launch EnviousWispr from **Applications** rather than the disk image so update checks work properly. Intel Macs are not supported, though built-in Apple Dictation works there.

## 2. Setup and permissions

On first launch, Setup picks starting models for your language and your Mac's memory:

- **Speech model:** Setup usually picks **Parakeet Ultra** for English and supported European languages, **Cohere Small** or **Cohere Large** for languages such as Japanese, Korean, or Chinese (recommending **Cohere Small** on M1 Macs or Macs with under 16 GB of memory), or **Whisper** for broader coverage.
- **AI Polish:** Setup preselects **EG-1** (our own free on-device cleanup models, **EG-1**, **EG-1 Mini**, and **EG-1 Micro**, scoring 96.8%, 95.6%, and 92.4% on our 1,462-case English cleanup test at [public cleanup benchmarks](/benchmarks/)) tuned for your Mac. If you run macOS 26 or later on a Mac with Apple Intelligence turned on, you can pick **Apple Intelligence** during setup instead.

While **EG-1** downloads on the **Almost ready** screen, click **Skip ahead** if you'd like to try the practice box on basic cleanup right away while the model finishes in the background. See [Model Downloads and Management](/help/model-downloads-and-management/) if a download stalls.

Grant two permissions when Setup asks:

1. **Microphone:** Click **Allow** so EnviousWispr can hear your voice locally. Audio never leaves your Mac. If you skipped it, turn it on in **System Settings > Privacy & Security > Microphone**.
2. **Accessibility:** This lets a standalone modifier key like Right Option trigger recording and lets EnviousWispr paste text into other apps. In Setup, click **Open Settings** under **Accessibility** (or **Open again** if shown). Because macOS steps differ by version, follow our [Accessibility help article](/help/accessibility-permission-not-working/) or [permissions overview](/help/granting-permissions-microphone-accessibility-and-automation/) if needed.

An optional **Automation** prompt for System Events appears only if an app blocks both direct insertion and `Cmd+V`.

## 3. Hold, speak, and release

Click into a Slack thread with Priya, hold **Right Option**, and speak naturally without pausing to clean up your phrasing:

"Hey Priya, I checked the calendar for Thursday's release checklist, um let's push the team sync to 2 p.m. so QA has time to finish."

When you release the key, you'll hear a quiet chime and see the recording pill close. Short dictations on Apple Silicon transcribe in under a second; AI polish runs right after and takes a bit longer on longer takes. Slack receives clean text ready to send: "Hey Priya, I checked the calendar for Thursday's release checklist. Let's push the team sync to 2 p.m. so QA has time to finish."

Your words go back to the exact window and text field where your cursor sat when recording began. In local apps, **Restore clipboard after paste** puts your previous clipboard back automatically; on remote screens or if a paste fails, your dictation stays on the clipboard so nothing is lost. See [How Text Gets Pasted](/help/how-text-gets-pasted-into-your-app/), [Clipboard Preservation](/help/clipboard-preservation/), and [Remote Desktops and VMs](/help/dictating-into-remote-desktops-and-virtual-machines/) for details.

## 4. A few settings worth knowing later

Click the menu bar icon and choose **Open EnviousWispr** whenever you want to tune things:

- **Speech models:** Under **Dictation Settings > Engine**, Parakeet Ultra covers 25 European languages, Cohere Large and Cohere Small cover 14, and Whisper covers 99+ languages as an ~886 MB download. Pick a single **Spoken language** there too, including **English (UK)** for British spelling. ([Compare speech models](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).)
- **AI Polish:** Under **AI Polish**, our own **EG-1** models ([three sizes](/blog/meet-the-new-eg-1-three-sizes/): **EG-1** 96.8%, **EG-1 Mini** 95.6%, **EG-1 Micro** 92.4% on our 1,462-case English cleanup test at [public cleanup benchmarks](/benchmarks/), under the EG-1 Community Model License) and **S1-mini** (~484 MB) run locally on macOS 14+, including macOS 14 and 15. **Apple Intelligence** runs locally on macOS 26+ when turned on in System Settings; if you choose Apple Intelligence on macOS 14 or 15 where its model framework isn't available, EnviousWispr skips AI polish and runs basic local cleanup and formatting instead. Turn **Enable AI Polish** off if you want basic cleanup alone. ([Compare polish options](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/).)
- **Ollama and cloud providers:** Downloaded **Ollama** models stay on your Mac. Hosted Ollama models (requiring Ollama sign-in), **OpenAI** (with your ChatGPT Plus or Pro plan or an API key), **Gemini** (API key), and **Claude** (API key) send selected text straight from your Mac to that provider. Read [how cloud polish works](/blog/cloud-ai-polish-not-stored/) and [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) before picking a cloud model.
- **Dictionary and Snippets:** Fixing a misheard word in a supported app teaches **Self-Learning Dictionary**, controlled under **Dictionary > Self-Learning**, with learned entries saved in **Dictionary > Your Words** under **Auto-learned**. Highlight a word in an app that lets EnviousWispr read your selection and press **Control Shift W** for **Quick Add**, or set up **Snippets** (backslash plus a trigger) for `{{date}}`, `{{time}}`, and `{{clipboard}}`. ([Self-Learning Dictionary](/help/self-learning-dictionary/), [Quick Add](/help/adding-a-word-from-your-selection/), [Using Snippets](/help/using-snippets/).)
- **Hands-free and recovery:** In **Push to Talk**, double-press your keybind or press Space while holding a standalone modifier key to lock recording for up to an hour, then press once to finish. Pressing **Escape** stops without pasting, and **Escape Recovery** keeps that take in **History** for 24 hours by default. ([Hands-Free Mode](/help/hands-free-mode-long-dictation/), [Escape Recovery](/help/escape-recovery/).)
- **Recordings in History:** **Save new dictation audio** is on by default under **App Settings > Recordings**, keeping local playback clips on your **Dictations** cards in **History** until you delete them or change your retention window ([History](/help/transcript-history/), [Privacy Overview](/help/privacy-overview/)).

| What stays on your Mac | What goes out only if you turn it on |
|---|---|
| Microphone audio, speech recognition, local cleanup, History, Dictionary, Snippets, EG-1, S1-mini, Apple Intelligence, downloaded Ollama models | Cloud dictation polish (OpenAI, Gemini, Claude, or hosted Ollama) sends dictated text, cleanup instructions, applicable custom words, and the destination app name straight from your Mac to that provider, never Envious Labs (audio still stays on your Mac). |

Dictation audio stays on your Mac, and Envious Labs does not receive or process your transcripts or custom words during dictation or AI Polish. See [What Data Is Collected](/help/what-data-is-collected/), [Privacy Overview](/help/privacy-overview/), and [Sending Feedback](/help/sending-feedback/) for full diagnostic details.

## Quick troubleshooting

- **Paste isn't working:** Check **App Settings > Permissions > Accessibility** against our [Accessibility guide](/help/accessibility-permission-not-working/). For VMs or remote desktop apps, **Remote desktop paste** under **Dictation Settings > Clipboard** defaults to **Off (copy only)**; in Apple Screen Sharing, enable **Edit > Use Shared Clipboard**.
- **First word gets cut off:** On your first take after launch, pause a beat after pressing the key. The half-second pre-roll buffer stays active for the **Microphone readiness** window (30 sec by default) under **Dictation Settings > Microphone**, which you can raise to **60 sec** or **Always**. See [First Word Gets Cut Off](/help/first-word-gets-cut-off/).
- **No audio captured:** Confirm Microphone permission and your selected input device under **Dictation Settings > Microphone**.

From here, you can dive into our [offline dictation guide](/blog/macos-dictation-offline-private/) or [compare dictation tools](/compare/).

## Frequently asked questions

### Do I need an account or API key to use EnviousWispr?

No. EnviousWispr works right away with local speech recognition and basic cleanup or on-device AI polish, with no account, trial, or subscription. Under **AI Polish**, you can also sign in with a ChatGPT Plus or Pro plan, add an OpenAI, Gemini, or Claude API key, or sign in to a hosted Ollama model.

### Which permissions does EnviousWispr request, and why?

Microphone access lets EnviousWispr record your voice locally on your Mac. Accessibility access lets standalone modifier keybinds like Right Option start recording and lets EnviousWispr paste text into apps. Automation access is optional and only appears if direct and `Cmd+V` paste routes fail.

### Can EnviousWispr run on Intel Macs or older macOS versions?

EnviousWispr for Mac requires Apple Silicon (M1 or later) and macOS 14 Sonoma or newer; Intel Macs are not supported. Built-in Apple Dictation works on Intel Macs, and there is also a separate free [Android app](/android/) on Google Play for Android 13+ phones that lets you keep your own keyboard and includes **EG-1 Micro**, **Cohere Small**, **Self-Learning Dictionary**, and **Snippets** ([compare Android offline voice-to-text apps](/compare/best-offline-voice-to-text-android/)).

### Will EnviousWispr work in my favorite app?

EnviousWispr pastes into the text field where your cursor was when recording started, across native apps, browsers, Slack, VS Code, Notion, and Terminal. If paste is blocked or the window closed, it leaves your text on the clipboard and alerts you, so you can press **Control Command V** or check **History**.

### How do I uninstall EnviousWispr?

Quit EnviousWispr, drag it from **Applications** to the Trash, and delete `~/Library/Application Support/EnviousWispr` if you want to remove local history, custom words, and downloaded models. See our [uninstall guide](/help/uninstalling-enviouswispr/) for removing preferences and Keychain items too.
