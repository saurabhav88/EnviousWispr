---
title: "Fix a Misheard Name Once With Self-Learning Dictionary"
description: "Correct a misheard name or term right where EnviousWispr pasted it, and a local check on your Mac can learn the fix for next time."
topic: writing-productivity
pubDate: 2026-12-19
updatedDate: 2026-12-25
tags: ["dictionary", "self-learning", "custom words", "accuracy", "macos"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "self-learning dictionary"
  - "dictation custom words mac"
  - "fix misheard name dictation"
  - "enviouswispr dictionary"
  - "on-device dictation correction"
faqs:
  - question: "How long do I have to undo a learned word?"
    answer: "The confirmation pill gives you 12 seconds to click Undo. Moving your pointer over the pill pauses the countdown, and moving it away leaves at least 2 seconds."
  - question: "Why didn't Self-Learning Dictionary learn a fix in VS Code or Cursor?"
    answer: "VS Code and editors built on it (Cursor, Windsurf, and Antigravity IDE) share editor text with macOS Accessibility only when Screen Reader Optimized mode is on. Press Cmd+Shift+P and run Toggle Screen Reader Accessibility Mode."
  - question: "Does Self-Learning Dictionary send my words or edits off my Mac?"
    answer: "No. Edit watching, the correction model, and learned-word checks stay on your Mac. Text only leaves if you opt into cloud AI Polish (OpenAI, Gemini, Claude, or hosted Ollama), after local fixes run. See AI Polish and Cloud Data for details."
  - question: "Will editing ordinary words pollute my dictionary?"
    answer: "Almost never. An edit saves only when Learn new words is ready and either the correction model approves it or a repeated fix has a non-sentence-start capital or digits. Lowercase swaps never use the shortcut, and two Undo or delete actions block a pair."
---

Every time speech recognition spells a colleague's surname wrong, opening the app to add a custom entry breaks your focus.

In EnviousWispr, a free Mac dictation app (Apple Silicon, macOS 14 or newer, GPLv3), **Self-Learning Dictionary** watches inline fixes right where you pasted and learns the right spelling on your Mac. Fix the word inside Mail, Slack, or most text boxes, and keep working.

## How correcting a word teaches EnviousWispr

Say you dictate `"send it to Kowalski"` and the app pastes `"send it to Kaliski"`. Instead of opening **Dictionary** > **Your Words**, click into the pasted text and change `"Kaliski"` to `"Kowalski"`. EnviousWispr watches the pasted field for up to 60 seconds through macOS Accessibility (the same permission used for automatic paste), while never watching password fields or clipboard-only text.

It treats your edit as finished when you move the cursor off the word, send the message (in most apps, when sending clears or closes the field), or dictate again within a minute before leaving that app. If you only pause or switch apps, the check needs higher confidence before saving so a half-typed word isn't captured.

When **Learn new words** is **Ready** under **Dictionary** > **Self-Learning**, an edit saves through one of two paths:

- **The correction model approves it:** A small model on your Mac (~320 MB download, shown as 305 MB in the app) checks whether your edit fixed a misheard word rather than rewriting a sentence. If both sides share a possessive `'s` on a capitalized name (like `"Kaliski's"` fixed to `"Kowalski's"`), EnviousWispr strips the `'s` and learns the base name `"Kowalski"`, while ignoring contractions like `"it's"` or `"that's"`.
- **A repeat or look-alike qualifies:** If the correction model turned down an earlier fix after you finished editing, repeating it or fixing a close look-alike misspelling in a later dictation can still qualify when the fixed word has a non-sentence-start capital or mixes letters and digits (like `"CENIT"`, `"TeamViewer"`, or `"Tele2"`). Purely lowercase swaps like `"got"` to `"received"` never use that shortcut.

When a fix saves, a confirmation pill appears with nothing else for you to confirm: **Added to dictionary** for a new word (with `"Kaliski"` saved as its mishearing), or **Updated in dictionary** when a word already in **Your Words** or a vocabulary pack gained a new sound-alike.

## Undo and blocking unwanted fixes

If it saves a fix you didn't want, you have 12 seconds to click **Undo**. Moving your pointer over the pill pauses the countdown and leaves at least 2 seconds after you move away; clicking **×** closes the pill while keeping the word.

You can inspect or delete learned entries anytime under **Dictionary** > **Your Words** with the **Auto-learned** filter (auto-learned words and sound-alikes carry a small sparkle icon). Saying no twice to the same fix, with **Undo** or by deleting the word (or removing an auto-learned sound-alike and saving), blocks that misspelling-to-word pair. Under **Dictionary** > **Self-Learning**, clicking the blocked count on the **Learning memory** row opens the **Blocked words** window, where you can **Unblock** single pairs or choose **Reset learning memory…**.

## How it fixes future dictations without blind find-and-replace

EnviousWispr never blindly runs find-and-replace everywhere with learned words. When a later dictation contains a saved mishearing, a word check on your Mac asks whether that spot in the sentence meant the learned word. If you taught `"Tuist"` to fix `"Twist"`, `"the Twist build failed"` becomes `"the Tuist build failed"`, while `"a plot twist"` stays `"twist"`.

| Your AI Polish choice | Word check used |
| --- | --- |
| **EG-1**, **EG-1 Mini**, **EG-1 Micro**, or **S1-mini** | That model's built-in word check |
| **Apple Intelligence**, downloaded or hosted **Ollama**, cloud API, or **Off** | **Envious Word Check** |

**Envious Word Check** is about 500 MB, loads on demand, and unloads after roughly 10 minutes idle. When **Enable Dictionary** and **Fix words it learned** are on and the word check is **Ready**, it runs across all dictation languages for live dictation (up to about 2.5 seconds) and **Transcribe a File** (up to about 1.2 seconds more per section of a long file). Even with cloud AI Polish on, learned-word fixes run on your Mac first.

## Using VS Code, Cursor, and other code editors

Native Mac apps, terminals like Ghostty, web-based apps like WhatsApp, and standard browser text fields share text through Accessibility automatically. VS Code and editors built on it (Cursor, Windsurf, and Antigravity IDE) share editor tab text only when **Screen Reader Optimized** mode is on:

1. Press **Cmd+Shift+P** in the editor.
2. Run **Toggle Screen Reader Accessibility Mode**.
3. Confirm **Screen Reader Optimized** appears in the status bar.

Dictation still pastes either way; turning this mode on lets Self-Learning Dictionary read your inline edits there.

## What stays on your Mac

Watching edits, judging them, running the word check, and storing **Learning memory** all stay on your Mac, and Envious Labs never sees watched text, fixed words, or mishearings. Under **App Settings** > **Privacy**, the two app-wide switches (**Share usage metrics** and **Send crash reports**, both on by default) send only content-free counts and error states for this feature. If you opt into cloud AI Polish (OpenAI, Gemini, Claude, or a hosted Ollama model), your text goes straight from your Mac to that provider under your own account after learned-word fixes finish.

See full details in [Self-Learning Dictionary](/help/self-learning-dictionary/), manage words manually in [Adding Custom Words](/help/adding-custom-words/), check telemetry in [What Data Is Collected](/help/what-data-is-collected/), or read [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).
