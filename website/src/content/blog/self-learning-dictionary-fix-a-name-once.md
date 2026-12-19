---
title: "Fix a Misheard Name Once With Self-Learning Dictionary"
description: "Correct a misheard name or term right where EnviousWispr pasted it, and a local check on your Mac remembers the fix for next time."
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
    answer: "VS Code and editors built on it (such as Cursor, Windsurf, and Antigravity IDE) only share editor text with macOS Accessibility when Screen Reader Optimized mode is switched on. Press Cmd+Shift+P and run Toggle Screen Reader Accessibility Mode."
  - question: "Does Self-Learning Dictionary send my words or edits off my Mac?"
    answer: "No. Watching your edit, judging it with the local correction model, and checking words in future dictations all run on your Mac. Envious Labs never receives the text you dictated, the text watched, or the word you fixed."
  - question: "Will editing ordinary words pollute my dictionary?"
    answer: "No. A local correction model checks whether your edit fixed a misheard word rather than rewrote a sentence. Purely lowercase word swaps never take the quick repeat shortcut, and saying no twice to a fix blocks it."
---

Every time speech recognition spells a colleague's name wrong, opening Settings to add a custom entry breaks your focus. **EnviousWispr** is a free, open-source (**GPLv3**) dictation app for Apple Silicon Macs (macOS 14 or later, with a separate Android app), and its **Self-Learning Dictionary** lets you teach a spelling once right inside the text you pasted.

Fix the word inside Mail, Slack, or your editor, keep working, and EnviousWispr saves the fix locally on your Mac.

## How fixing a word once teaches EnviousWispr

Suppose you dictate `"send it to Saoirse"` and the app pastes `"send it to Sasha"`. Rather than opening **Dictionary** > **Your Words**, click into the pasted text and change `"Sasha"` to `"Saoirse"`.

EnviousWispr watches the pasted field for up to 60 seconds through macOS Accessibility (the same permission already used for automatic paste; password fields and clipboard-only text are never watched). Once you move the cursor off the word, send the message, or dictate again, a small local **correction model** (~320 MB download, shown as 305 MB in the app) runs on your Mac's chip and checks one question: was the new word what you actually said, spelled the way you wanted?

When it agrees, a confirmation pill appears:

- **Added to dictionary** for a brand-new word, with `"Sasha"` attached as its mishearing.
- **Updated in dictionary** when the word was already in **Your Words** or a vocabulary pack and gained a new sound-alike.

Your change is already saved, with nothing else to confirm.

## The 12-second Undo pill and automatic blocking

If the pill saves a fix you did not intend, you have **12 seconds** to click **Undo**. Moving your pointer over the pill pauses the countdown, leaving at least 2 seconds after you move away, and clicking **×** closes the pill while keeping the change.

You can also inspect or delete learned entries anytime under **Dictionary** > **Your Words** using the **Auto-learned** filter (auto-learned words and sound-alikes carry a small sparkle icon). Saying no to the same fix twice, either via **Undo** or by deleting a learned word or sound-alike, blocks that misspelling-to-word pair. Manage or clear blocks under **Dictionary** > **Self-Learning** > **Learning memory** (**Blocked words**).

For capitalized names, brands, or alphanumeric terms (such as `"CENIT"` or `"Tele2"`), repeating a fix in a later dictation, or fixing a close look-alike misspelling across two dictations, can still teach the word if the correction model turned it down at first. Purely lowercase ordinary swaps like `"got"` to `"received"` never take that shortcut.

## How learned words fix future dictations locally

A learned word never blindly finds-and-replaces everywhere. When a later dictation includes a saved mishearing, a local **word check** on your Mac asks whether that spot in the sentence meant the learned word. If you taught `"Tuist"` to fix the mishearing `"Twist"`, `"the Twist build failed"` becomes `"the Tuist build failed"` while `"a plot twist"` stays `"twist"`.

The word check runs across all dictation languages, for live dictation and **Transcribe a File**:

- With **EG-1**, **EG-1 Mini**, **EG-1 Micro**, or **S1-mini**, that model's built-in word check runs locally.
- With **Apple Intelligence**, a **downloaded or hosted Ollama model**, a cloud provider, or no AI Polish, **Envious Word Check** (~500 MB download) loads on demand and unloads after about 10 minutes idle.

Even when you pick cloud AI Polish, the word check runs locally on your Mac first.

## Using VS Code, Cursor, and other code editors

Native Mac apps, terminals like Ghostty, web-based apps like WhatsApp, and standard browser text boxes normally share text through Accessibility.

Editors built on VS Code, including **VS Code**, **Cursor**, **Windsurf**, and **Antigravity IDE**, share editor tab text with macOS Accessibility only when **Screen Reader Optimized** mode is switched on:

1. Press **Cmd+Shift+P** in the editor.
2. Run **Toggle Screen Reader Accessibility Mode**.
3. Confirm **Screen Reader Optimized** appears in the status bar.

Dictation still pastes either way; turning this mode on lets the Self-Learning Dictionary read your inline fixes there.

## What stays on your Mac vs optional metadata

Watching edits, judging them with the correction model, running the word check, and storing **Learning memory** stay on your Mac. Envious Labs never receives watched text, fixed words, or attached mishearings.

Two optional switches under **App Settings** > **Privacy** control strictly content-free telemetry:

- **Share usage metrics** (on by default): reports anonymous states and counts (watch duration, broad app type and identifier, whether a word saved, whether **Undo** ran), never any words.
- **Send crash reports** (on by default): sends one content-free error code per launch if the correction model fails to load.

If you opt into cloud AI Polish (OpenAI, Gemini, Claude, or a hosted Ollama model), your dictated text goes directly to that provider under your own account after local learned-word fixes run.

Read every detail in [Self-Learning Dictionary](/help/self-learning-dictionary/), manage entries manually in [Adding Custom Words](/help/adding-custom-words/), or review telemetry in [What Data Is Collected](/help/what-data-is-collected/).
