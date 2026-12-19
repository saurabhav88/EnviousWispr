---
title: "Fix a Misheard Name Once With Self-Learning Dictionary"
description: "Correct a misheard name or term right where EnviousWispr pasted it, and a local check on your Mac can learn the fix for next time."
topic: writing-productivity
pubDate: 2026-12-19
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
    answer: "VS Code and editors built on it, such as Cursor, Windsurf, and Antigravity IDE, share editor text with macOS Accessibility only when Screen Reader Optimized mode is on. Press Cmd+Shift+P and run Toggle Screen Reader Accessibility Mode."
  - question: "Does Self-Learning Dictionary send my words or edits off my Mac?"
    answer: "No. Watching your edit, judging it with the local correction model, and checking words in future dictations all run on your Mac, and Envious Labs never receives your dictated text, watched edits, or fixed words. Only if you opt into cloud AI Polish, such as OpenAI, Gemini, Claude, or a hosted Ollama model, does your dictated text, along with cleanup instructions, applicable custom words, and the app name when dictating, go straight from your Mac to that provider after local learned-word fixes run."
  - question: "Will editing ordinary words pollute my dictionary?"
    answer: "No. An edit can be learned only when Learn new words is ready and either the local correction model approves it or an eligible repeat of a capitalized name, brand, or alphanumeric term qualifies. Purely lowercase word swaps never take the repeat path, and saying no twice to a fix blocks it."
---

Every time speech recognition spells a colleague's name wrong, opening Settings to add a custom entry breaks your focus.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs on macOS 14 Sonoma or later, licensed under GPLv3, with a separate free Android app. In the Mac app, **Self-Learning Dictionary** watches inline fixes right where you pasted and can learn the right spelling locally on your Mac.

Fix the word inside Mail, Slack, or your editor, and keep working.

## How fixing a word can teach EnviousWispr

Suppose you dictate `"send it to Saoirse"` and the app pastes `"send it to Sasha"`. Instead of opening **Dictionary** > **Your Words**, click into the pasted text and change `"Sasha"` to `"Saoirse"`.

EnviousWispr watches the pasted text field for up to 60 seconds through macOS Accessibility, the same permission used for automatic paste. Password fields and clipboard-only text are never watched.

Finishing counts when you move the cursor off the word, send the message when sending clears or closes the watched field, or dictate again. If you only pause or switch apps, the check must be surer before saving because a half-typed word looks the same.

An edit can be learned when **Learn new words** is **Ready** under **Dictionary** > **Self-Learning**, through either of two local paths:

- **Local correction model approves:** A small local correction model runs on your Mac's chip. It is about a 320 MB download, shown as 305 MB in the app, and checks whether your edit fixed a misheard word rather than rewrote a sentence.
- **Eligible repeat or look-alike qualifies:** Say the correction model turned down an earlier fix after you finished editing. If you repeat that fix or fix a close look-alike misspelling in a later dictation, capitalized names, brands, or alphanumeric terms like `"CENIT"` or `"Tele2"` can still qualify to be learned. Purely lowercase swaps like `"got"` to `"received"` never take that shortcut.

When a fix saves, a confirmation pill appears:

- **Added to dictionary** for a new word, with `"Sasha"` attached as its mishearing.
- **Updated in dictionary** when the word was already in **Your Words** or a vocabulary pack and gained a new sound-alike.

Your change is already saved, with nothing else to confirm.

## The 12-second Undo pill and automatic blocking

If the pill saves a fix you did not intend, you have 12 seconds to click **Undo**. Moving your pointer over the pill pauses the countdown and leaves at least 2 seconds after you move away. Clicking **×** closes the pill while keeping the change.

Inspect or delete learned entries anytime under **Dictionary** > **Your Words** with the **Auto-learned** filter. Auto-learned words and sound-alikes carry a small sparkle icon. Saying no to the same fix twice, via **Undo** or by deleting it, blocks that misspelling-to-word pair. Manage or clear blocks under **Dictionary** > **Self-Learning** > **Learning memory** > **Blocked words**.

## How learned words fix future dictations locally

A learned word never blindly runs find-and-replace everywhere. When a later dictation contains a saved mishearing, a local word check on your Mac asks whether that spot in the sentence meant the learned word. If you taught `"Tuist"` to fix `"Twist"`, `"the Twist build failed"` becomes `"the Tuist build failed"`, while `"a plot twist"` stays `"twist"`.

| Your AI Polish choice | Local word check used |
| --- | --- |
| EG-1, EG-1 Mini, EG-1 Micro, or S1-mini | That model's built-in word check |
| Apple Intelligence, downloaded or hosted Ollama, cloud API, or Off | **Envious Word Check**, about 500 MB, loads on demand and unloads after about 10 minutes idle |

When **Enable Dictionary** and **Fix words it learned** are on and the word check is **Ready**, that check runs locally across all dictation languages for live dictation and **Transcribe a File**, within its processing timeout. Even when you pick cloud AI Polish, the word check runs on your Mac first.

## Using VS Code, Cursor, and other code editors

Native Mac apps, terminals like Ghostty, web-based apps like WhatsApp, and standard browser text boxes normally share text through Accessibility.

VS Code and editors built on it, including Cursor, Windsurf, and Antigravity IDE, share editor tab text with Accessibility only when **Screen Reader Optimized** mode is on:

1. Press **Cmd+Shift+P** in the editor.
2. Run **Toggle Screen Reader Accessibility Mode**.
3. Confirm **Screen Reader Optimized** appears in the status bar.

Dictation still pastes either way. Turning this mode on lets the Self-Learning Dictionary read your inline fixes there.

## What stays on your Mac vs. optional metadata

Watching edits, judging them with the correction model, running the word check, and storing **Learning memory** all stay on your Mac. Envious Labs never receives watched text, fixed words, or attached mishearings.

For the Self-Learning Dictionary, two optional switches under **App Settings** > **Privacy** control strictly content-free reporting:

- **Share usage metrics:** On by default. Reports anonymous states and counts, such as watch duration, broad app kind and identifier, whether a word saved, and whether **Undo** ran, never your words.
- **Send crash reports:** On by default. Can send one content-free error report per error kind per launch if the correction model fails to load, returns an unusable answer, or has a request that could not be built. It never includes dictated or watched text.

If you opt into cloud AI Polish, such as OpenAI, Gemini, Claude, or a hosted Ollama model, local learned-word fixes run on your Mac first. Then your dictated text, along with cleanup instructions, applicable custom words, and the app name when dictating, goes straight from your Mac to that provider under your own account.

Read every detail in [Self-Learning Dictionary](/help/self-learning-dictionary/), manage entries manually in [Adding Custom Words](/help/adding-custom-words/), or review telemetry in [What Data Is Collected](/help/what-data-is-collected/).
