---
title: "Voice Input for RSI on macOS: Hands-Free Dictation"
description: "Practical ways to shift high-word-count writing off your keyboard on Mac using hands-free triggers, mouse buttons, snippets, and local dictation."
topic: writing-productivity
pubDate: 2026-03-12
updatedDate: 2026-12-25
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

When typing hurts or tires your hands, ordinary workday writing adds up fast. Emails, chat replies, support tickets, and meeting notes ask for thousands of keystrokes before you ever touch deeper work.

Dictation is not medical treatment, and it does not replace every input tool or accessibility setting. Code navigation, spreadsheet edits, keyboard shortcuts, and pointer control still depend on ergonomic care, pointing devices, and built-in macOS assistive tools. What a free, open-source (GPLv3) Mac dictation app like EnviousWispr (Apple Silicon, macOS 14 Sonoma or later) does reliably is shift high-word-count prose off your keyboard and drop finished text where your cursor sat when you started.

## Recording without holding a key down

Holding down a key while talking can strain the very finger or thumb you're trying to rest. Click the menu bar icon and choose **Open EnviousWispr**, then check **Keybinds** for five hands-free options:

| Trigger option | How it works |
|---|---|
| **Double-press lock** | In Push to Talk, press and release your keybind twice within half a second to lock recording on. Press once to finish, or triple-press to cancel. |
| **Hold plus Space** | When your Push to Talk keybind is a standalone modifier like Right Option or Command, hold it and tap Space to lock, then let go. |
| **Toggle mode** | Switch **Recording mode** to **Toggle**. Tap once to start recording and tap again to stop and paste. |
| **Sticky Keys & Voice Control** | With macOS Sticky Keys on and a single Option or Control keybind in Toggle mode, turn on **Sticky Keys: one tap starts and stops** in **Keybinds**. |
| **Auto-stop on silence** | Under **Dictation Settings > Engine**, turn on **Stop recording on silence** with a **Pause duration** from 0.5 to 5 seconds. It ships off by default. |

## Starting dictation from a mouse button

Aaron Wu maps a spare mouse thumb button to **F13** in **Toggle** mode for afternoon support tickets so his hands don't need to reach for the keyboard between replies. Because **Keybinds** listens for keyboard keys rather than raw mouse clicks, remap a side or thumb button to an unused key first (**F13 through F20** work cleanly since Mac keyboards stop at F12) in your mouse software or Karabiner-Elements. Then click **Start / stop recording** in **Keybinds**, press that mouse button, and switch to **Toggle** mode so you never hold it down while speaking ([Using a Mouse Button](/help/using-a-mouse-button-for-dictation/)).

## Long-form dictation up to one hour

Dictating memos, outlines, or status updates feels much calmer when no timer cuts you off mid-thought. A single hands-free or **Toggle** recording runs up to one hour; one minute before the cap, EnviousWispr warns you, then stops cleanly and transcribes everything you said ([Hands-Free Mode](/help/hands-free-mode-long-dictation/)). In local apps, it pastes straight into your active field and restores your previous clipboard afterward ([Clipboard Preservation](/help/clipboard-preservation/)).

## Fewer follow-up edits with Snippets and Dictionary

Dictation reduces strain most when you aren't retyping fixed names or links by hand:

- **Snippets:** Save email addresses, calendar links, signatures, or status blocks behind `backslash` plus a trigger, with live `{{date}}`, `{{time}}`, and `{{clipboard}}` fill-ins that **AI Polish** leaves untouched ([Using Snippets](/help/using-snippets/)).
- **Self-Learning Dictionary:** Fix a misheard word in a supported pasted field and [Self-Learning Dictionary](/help/self-learning-dictionary/) can save both the spelling and mishearing locally on your Mac, or highlight a word and press **Control Shift W** for **Quick Add**.

## Keeping sensitive notes on your Mac

People managing RSI often dictate health notes, therapy updates, or HR messages. All four speech models run on your Mac: Parakeet Ultra (25 European languages), Cohere Large and Cohere Small (14 languages), and Whisper (99+ languages). Your voice never leaves your Mac, and you control whether local playback audio is kept via **Save new dictation audio** under **App Settings > Recordings** ([History](/help/transcript-history/)).

Under **AI Polish**, turn **Enable AI Polish** off for basic local cleanup and custom words alone, or pick an on-Mac model (**EG-1** in three sizes, **Apple Intelligence** on macOS 26+ when turned on, **S1-mini**, or a downloaded **Ollama** model). See [Privacy Overview](/help/privacy-overview/) and [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) before choosing a cloud option, [compare dictation tools](/compare/), or [download EnviousWispr free](/#download).
