---
title: "Voice Input for RSI on macOS: Hands-Free Dictation"
description: "Practical ways to shift high-volume writing off your keyboard on Mac using hands-free triggers, mouse buttons, snippets, and local dictation."
topic: writing-productivity
pubDate: 2026-03-12
updatedDate: 2026-12-19
tags: ["accessibility", "rsi", "voice-input", "workflow", "hands-free"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "voice input for rsi mac"
  - "hands free dictation macos"
  - "mouse button dictation mac"
  - "offline rsi dictation app"
faqs:
  - question: "Do I have to hold a key down while dictating with EnviousWispr?"
    answer: "No. In Push to Talk mode you can double-press your keybind within half a second, or press Space while holding a standalone modifier key, to lock recording hands-free. You can also switch Keybinds > Recording mode to Toggle so one tap starts recording and the next tap stops it."
  - question: "Can I trigger dictation from a mouse button?"
    answer: "Yes, if your mouse button sends a keyboard key. Remap an extra side or thumb button to an unused key such as F13 through F20 using your mouse software or Karabiner-Elements, then assign that key in Keybinds. Toggle mode works well with a mouse button."
  - question: "How long can one hands-free recording run?"
    answer: "A single recording can run up to one hour. EnviousWispr warns you one minute before the limit, then stops automatically and transcribes everything you said."
  - question: "Does EnviousWispr replace all keyboard and accessibility tools?"
    answer: "No. Dictation takes load off repetitive prose like emails, messages, tickets, and notes, while code navigation, shortcuts, precise cursor control, and medical care remain separate needs. EnviousWispr also works alongside macOS Sticky Keys and Voice Control."
---

When typing causes pain or fatigue, ordinary workday writing adds up fast. Emails, chat replies, ticket descriptions, documentation, and notes demand thousands of keystrokes even on light days.

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs running macOS 14 Sonoma or later, with a separate free Android app. You speak into your microphone, your Mac transcribes locally without uploading audio, and the text pastes into whichever field has focus.

Dictation is not medical treatment, and it does not solve every accessibility or input need. Navigation shortcuts, precise code selection, spreadsheet edits, and pointer control still depend on ergonomic care, dedicated pointing devices, and assistive macOS features. What voice input does well is move high-volume prose off your keyboard.

## Recording modes without holding a key down

Sustained key holds can strain the fingers or thumb you are trying to rest. EnviousWispr offers multiple triggers under **Keybinds** that avoid holding keys:

- **Push to Talk with double-press lock:** Press and release your keybind twice within half a second to lock recording on. Speak with both hands relaxed, then press once to finish (or triple-press within half a second to cancel).
- **Hold plus Space:** When your Push to Talk keybind is a standalone modifier (Right Option, Fn/Globe, Command, Control, or Shift), hold only that key and tap Space to lock recording on, then let go.
- **Toggle mode:** Switch **Recording mode** to **Toggle**. One press starts recording; the next press stops and pastes. Nothing is held while you talk.
- **macOS Sticky Keys and Voice Control:** With macOS Sticky Keys on and a single Option or Control keybind in Toggle mode, turn on **Sticky Keys: one tap starts and stops** in **Keybinds**. Each tap starts or stops dictation, including Option or Control presses sent through macOS Voice Control.
- **Optional auto-stop on silence:** Under **Dictation Settings** > **Engine**, enable **Stop recording on silence** (off by default) with a **Pause duration** from 0.5 to 5 seconds so recordings end automatically after a pause.

## Triggering dictation from a mouse button

You can also start and stop dictation from a side or thumb button on a mouse. Because **Keybinds** captures keyboard keys rather than raw mouse clicks, remap a spare mouse button to an unused key first.

Keys **F13 through F20** work well because Mac keyboards stop at F12. Assign F13 in your mouse software, or use Karabiner-Elements on macOS to remap that mouse alone without touching your keyboard. Click **Start / stop recording** in **Keybinds**, press the mouse button, and choose **Toggle** mode so you do not hold a thumb button while talking. See [Using a Mouse Button for Dictation](/help/using-a-mouse-button-for-dictation/).

## Long-form dictation up to one hour

Drafting memos, outlines, or detailed updates takes uninterrupted speaking time. A single hands-free or Toggle recording runs **up to one hour**. One minute before the hour ends, EnviousWispr alerts you, then stops cleanly and writes out everything you said. See [Hands-Free Mode (Long Dictation)](/help/hands-free-mode-long-dictation/).

## Reducing follow-up edits with Snippets and Self-Learning Dictionary

Dictation only lowers strain when you do not have to retype corrections afterward:

- **Snippets:** Under **Snippets**, store repeated text like email addresses, calendar links, signatures, or status blocks behind `backslash` (default keyword) plus a trigger. Dynamic fill-ins (`{{date}}`, `{{time}}`, `{{clipboard}}`) insert live values, and AI Polish leaves snippets untouched word for word. See [Using Snippets](/help/using-snippets/).
- **Self-Learning Dictionary:** When a name or technical word comes out wrong, fixing it once inside the pasted text teaches the [Self-Learning Dictionary](/help/self-learning-dictionary/) locally on your Mac. (In VS Code, Cursor, Windsurf, or Antigravity IDE, turn on **Screen Reader Optimized** mode so edits are visible to macOS accessibility.) You can also highlight any word and press **Control Shift W** to add it manually.

## Offline reliability and privacy

People managing RSI often dictate sensitive health logs, therapy updates, or HR correspondence. EnviousWispr runs both speech engines locally on Apple Silicon: **Fast (Parakeet Ultra)** for 25 European languages and **All Languages (Whisper Large v3 Turbo via `transcribe.cpp`)** for 99+ languages. Once downloaded, dictation works completely offline.

Audio never leaves your Mac. Recordings sit in an encrypted backup on your Mac during dictation, and deletion is requested once text is saved; finished transcripts stay in **History** on your Mac until deleted. Keep cleanup local with deterministic rules alone (AI Polish off), **EG-1** (three sizes), **Apple Intelligence** (macOS 26+ with Apple Intelligence enabled; earlier macOS falls back to deterministic cleanup), **S1-mini**, or an **Ollama model you download to your Mac** (unlike Ollama hosted models, which run on Ollama's servers). Check [Privacy Overview](/help/privacy-overview/) or [compare dictation tools](/compare/).

Pair voice input for high-word-count prose with pointing devices or assistive shortcuts for precise editing, and [download EnviousWispr free](/#download) to set up hands-free dictation on your Mac.
