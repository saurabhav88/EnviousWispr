---
title: "Voice Input for RSI on macOS: Hands-Free Dictation"
description: "Practical ways to shift high-volume writing off your keyboard on Mac using hands-free triggers, mouse buttons, snippets, and local dictation."
topic: writing-productivity
pubDate: 2026-03-12
updatedDate: 2026-12-20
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

When typing hurts or tires your hands, ordinary workday writing adds up quickly. Emails, chat replies, tickets, and notes demand thousands of keystrokes before you ever touch deep work.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/). You speak into your mic, your Mac transcribes locally, and EnviousWispr delivers the text to the field where your cursor was when recording started.

Dictation is not medical treatment, and it does not replace every input tool or accessibility setting. Code navigation, spreadsheet edits, keyboard shortcuts, and pointer control still rely on ergonomic care, pointing devices, and built-in macOS assistive features. What dictation does reliably is take high-word-count writing off your keyboard.

## Recording without holding a key down

Holding down a key while talking can strain the exact finger or thumb you want to rest. EnviousWispr offers five hands-free options under **Keybinds**:

| Trigger option | How it works |
|---|---|
| **Double-press lock** | In Push to Talk, press and release your keybind twice within half a second to lock recording on. Press once to finish, or triple-press to cancel. |
| **Hold plus Space** | When your Push to Talk keybind is a standalone modifier like Right Option or Command, hold it and tap Space to lock, then let go. |
| **Toggle mode** | Switch **Recording mode** to **Toggle**. Tap once to start recording and tap again to stop and paste. |
| **Sticky Keys & Voice Control** | With macOS Sticky Keys on and a single Option or Control keybind in Toggle mode, turn on **Sticky Keys: one tap starts and stops** in **Keybinds**. |
| **Auto-stop on silence** | Under **Dictation Settings** > **Engine**, turn on **Stop recording on silence** with a **Pause duration** from 0.5 to 5 seconds. It ships off by default. |

## Starting dictation from a mouse button

You can also trigger dictation from a thumb or side button on your mouse. Because **Keybinds** listens for keyboard keys rather than raw mouse clicks, remap a spare mouse button to an unused key first.

Keys **F13 through F20** work cleanly because Mac keyboards stop at F12. Map a mouse button to F13 in your mouse software or Karabiner-Elements. Then click **Start / stop recording** in **Keybinds**, press that button, and switch to **Toggle** mode so you never hold a button while speaking. See [Using a Mouse Button for Dictation](/help/using-a-mouse-button-for-dictation/).

## Long-form dictation up to one hour

Dictating memos, outlines, or status updates feels much calmer when no timer cuts you off. One hands-free or Toggle recording runs up to one hour. One minute before the hour ends, EnviousWispr warns you, then stops cleanly and writes out everything you said. See [Hands-Free Mode (Long Dictation)](/help/hands-free-mode-long-dictation/).

For a successful clipboard paste into a local app, **Restore clipboard after paste** normally puts your previous clipboard back. If an app refuses paste or the target window closed, EnviousWispr leaves your text on the clipboard and notifies you, though a few apps do not verify missed pastes.

## Fewer follow-up edits with Snippets and Dictionary

Dictation only reduces strain when you do not have to retype fixed terms by hand:

- **Snippets:** Save email addresses, calendar links, signatures, or status blocks behind `backslash` plus a trigger. Live fill-ins like `{{date}}`, `{{time}}`, and `{{clipboard}}` insert current values, and AI Polish leaves snippet text untouched word for word. See [Using Snippets](/help/using-snippets/).
- **Self-Learning Dictionary:** Fix a misheard word in a supported field that shares edits via Accessibility. EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) **can** then learn both the spelling and mishearing locally. In VS Code, Cursor, Windsurf, or Antigravity IDE, turn on **Screen Reader Optimized** mode first.
- **Quick Add (`Control Shift W`):** Highlight a word in a readable app and press **Control Shift W** to open the **Quick Add** panel. Choose or confirm the word to save it under **Dictionary** > **Your Words**.

## Offline privacy for sensitive notes

People managing RSI often dictate health notes, therapy updates, or HR correspondence. All four speech models run locally on Apple Silicon: Parakeet Ultra for 25 European languages, Cohere Large and Cohere Small for 14, and Whisper Large v3 Turbo for 99+ languages. Once downloaded, dictation works without internet.

Your voice never leaves your Mac. During capture, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. Separately, **Save dictation recordings** stays on by default so playback clips stay in **History** until you delete them or change **App Settings** > **Recordings**.

Keep text local with deterministic cleanup by turning **Enable AI Polish** off, or choose an on-Mac model:

- **EG-1:** Our own free model in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+.
- **Apple Intelligence:** Free on macOS 26+ when Apple Intelligence is turned on in System Settings; earlier macOS skips to local basic cleanup.
- **S1-mini:** Free ~484 MB download for macOS 14+.
- **Downloaded Ollama models:** Local models you pull directly to your Mac.

Avoid **Ollama hosted models** (listed separately, requiring Ollama sign-in) and opt-in OpenAI, Gemini, or Claude keys when you want everything kept local. Anonymous usage and crash diagnostics contain no audio or dictated content and can be switched off under **App Settings** > **Privacy**.

Read [Privacy Overview](/help/privacy-overview/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download) to try hands-free dictation on your Mac.
