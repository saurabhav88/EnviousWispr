---
title: "Fix a Misheard Name Once With Self-Learning Dictionary"
description: "Correct a misheard name or term right where EnviousWispr pasted it, and a local check on your Mac can learn the fix for next time."
topic: writing-productivity
pubDate: 2026-12-19
updatedDate: 2026-12-27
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
    answer: "No. Watching your edits and running the small dictionary model stay on your Mac. Text leaves only if you choose cloud AI Polish (OpenAI, Gemini, Claude, or hosted Ollama), after local fixes run. See AI Polish and Cloud Data for details."
  - question: "Will editing ordinary words pollute my dictionary?"
    answer: "Almost never. An edit saves only when Learn new words is ready and either the dictionary model approves it, or you repeat a fix whose new word has digits or a capital letter that is not just from starting a sentence. Lowercase swaps never use that repeat shortcut. After two Undo or delete actions, that pair is blocked (or after one Undo for a name saved from your screen)."
---

Every time speech recognition spells a colleague's surname wrong, opening the app to add a custom entry breaks your focus.

In EnviousWispr, a free Mac dictation app (Apple Silicon, macOS 14 or newer, GPLv3), **Self-Learning Dictionary** watches inline fixes right where you pasted and learns the right spelling on your Mac. Fix the word inside Mail, Slack, or most text boxes, and keep working.

## How correcting a word teaches EnviousWispr

Say you dictate `"send it to Kowalski"` and the app pastes `"send it to Kaliski"`. Instead of opening **Dictionary** > **Your Words**, click into the pasted text and change `"Kaliski"` to `"Kowalski"`. EnviousWispr watches the pasted field for up to 60 seconds through macOS Accessibility (the same permission used for automatic paste), while never watching password fields or clipboard-only text.

It treats your edit as finished when you move the cursor off the word, send the message (in most apps, when sending clears or closes the field), or dictate again within a minute before leaving that app. If you only pause or switch apps, the check needs higher confidence before saving so a half-typed word isn't captured.

The dictionary model is built into the app, so there is nothing extra to download. When **Learn new words** is **Ready** under **Dictionary** > **Self-Learning**, an edit saves in one of two ways:

- **The dictionary model approves it:** A small model on your Mac checks whether your edit fixed a misheard word instead of rewriting a sentence. If both the original word and your fix end with a possessive `'s` on a capitalized name (like `"Kaliski's"` changed to `"Kowalski's"`), EnviousWispr strips the `'s` and learns the base name `"Kowalski"`, while ignoring contractions like `"it's"` or `"that's"`.
- **A repeat or look-alike qualifies:** If the model turned down an earlier fix after you finished editing, repeating it or fixing a close look-alike misspelling in a later dictation can still qualify when the fixed word mixes letters and digits or has a capital letter outside the start of a sentence (like `"CENIT"`, `"TeamViewer"`, or `"Tele2"`). Purely lowercase swaps like `"got"` to `"received"` never use that shortcut.

When a fix saves, a confirmation pill appears with nothing else for you to confirm: **Added to dictionary** for a new word (with `"Kaliski"` saved as its mishearing), or **Updated in dictionary** when a word already in **Your Words** or a vocabulary pack gained a new sound-alike.

## Names from your screen and email fixes

With AI polish on, **Use what's on screen** can spell a misheard English name of a person, company, or product the way your window shows it. When **Learn new words** is also on, EnviousWispr can save that name and show **Added to dictionary** with **Undo**. One **Undo** stops that fix from being saved again. Only broken spellings are saved, not real words, and a saved name can also replace another name that sounds the same until you undo or delete it.

If a pasted dictation used a spelling from your screen, EnviousWispr does not watch your edits to it.

You can teach an email address by hand too: fix a misheard address once with Self-Learning on, and EnviousWispr can write it correctly next time.

## Undo and blocking unwanted fixes

If it saves a fix you didn't want, you have 12 seconds to click **Undo**. Moving your pointer over the pill pauses the countdown and leaves at least 2 seconds after you move away. Clicking **×** closes the pill and keeps the word. If you start another dictation right away, the pill can appear after that dictation, unless a newer correction takes its place.

You can review or delete learned entries anytime under **Dictionary** > **Your Words** using the **Auto-learned** filter (auto-learned words and sound-alikes have a small sparkle icon). Rejecting the same fix twice, whether you click **Undo**, delete the word, or remove an auto-learned sound-alike and save, blocks that misspelling-to-word pair. A name saved from your screen is blocked on the first **Undo**. Under **Dictionary** > **Self-Learning**, click the blocked count on the **Learning memory** row to open the **Blocked words** window, where you can **Unblock** individual pairs or choose **Reset learning memory…**.

## How it fixes future dictations without blind find-and-replace

EnviousWispr never runs blind find-and-replace with learned words. When a later dictation includes a saved mishearing, the same small model on your Mac checks whether you meant the learned word in that sentence. If you taught `"Tuist"` to fix `"Twist"`, `"the Twist build failed"` becomes `"the Tuist build failed"`, while `"a plot twist"` stays `"twist"`.

One model handles this for every AI polish choice, including no polish. It needs **Enable Dictionary** and **Fix words it learned** turned on, and it works across all dictation languages for both live dictation and **Transcribe a File**. It can still miss a spot or change a word you meant. If an earlier version of EnviousWispr downloaded larger dictionary models, the app deletes them after you update.

## Using VS Code, Cursor, and other code editors

Native Mac apps, terminals like Ghostty, web-based apps like WhatsApp, and standard browser text fields share text through Accessibility automatically. VS Code and editors built on it (Cursor, Windsurf, and Antigravity IDE) share editor tab text only when **Screen Reader Optimized** mode is on:

1. Press **Cmd+Shift+P** in the editor.
2. Run **Toggle Screen Reader Accessibility Mode**.
3. Confirm **Screen Reader Optimized** appears in the status bar.

Dictation still pastes either way; turning this mode on lets Self-Learning Dictionary read your inline edits there.

## What stays on your Mac

Watching edits, judging them, checking learned words, and storing **Learning memory** all stay on your Mac. Envious Labs never sees your watched text, fixed words, or mishearings (see [What Data Is Collected](/help/what-data-is-collected/) and [Privacy Overview](/help/privacy-overview/)). If you opt into cloud AI Polish (OpenAI, Gemini, Claude, or a hosted Ollama model), your text goes straight from your Mac to that provider under your own account after learned-word fixes finish.

See full details in [Self-Learning Dictionary](/help/self-learning-dictionary/), manage words manually in [Adding Custom Words](/help/adding-custom-words/), check telemetry in [What Data Is Collected](/help/what-data-is-collected/), or read [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).
