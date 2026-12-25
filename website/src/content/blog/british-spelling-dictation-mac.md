---
title: "How to Get British Spelling When You Dictate on a Mac"
description: "Colour, not color. How to make dictation on your Mac write British spelling, what it changes, and the few words it leaves alone."
topic: tips-troubleshooting
pubDate: 2026-09-28
updatedDate: 2026-12-25
tags: ["dictation", "macos", "languages", "writing"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "british spelling dictation mac"
  - "uk english dictation mac"
  - "dictation colour not color"
  - "voice to text british english"
  - "speech to text uk spelling"
faqs:
  - question: "How do I get British spelling from dictation on a Mac?"
    answer: "In EnviousWispr, open Dictation Settings > Engine, click the button on the Spoken language row, and choose English (UK). Your next dictation writes colour, centre, and organise instead of American spellings."
  - question: "Why does my speech-to-text app spell colour as color?"
    answer: "Speech models train mainly on American English, so they recognise the word and transcribe it with American spelling regardless of your accent. Setting Spoken language to English (UK) converts the text after transcription."
  - question: "Does British spelling still work with AI polish on?"
    answer: "Yes. EnviousWispr converts spelling before AI polish runs and checks it again after, catching any American spelling a polish model puts back. Transcribe a File has its own setting: choose English (UK) under Language of this file."
  - question: "Which words does it leave alone?"
    answer: "Meaning-dependent words such as program, check, practice, license, meter, story, and tire stay as transcribed rather than guessed. Mid-sentence proper names and words in your custom dictionary are also kept as written."
---

If you write in British English, dictation has a small, constant annoyance built in. You say "colour" and it writes "color". You say "organisation" and get "organization". Each one is a two-second fix, and after a page of dictation there are twenty of them.

EnviousWispr is a free Mac dictation app that added an **English (UK)** option in version 2.5.1 so you can stop fixing spelling by hand.

## Why dictation writes American spelling

EnviousWispr's four on-device speech models (**Parakeet Ultra**, **Cohere Large**, **Cohere Small**, and **Whisper**) usually write English with American spelling. When you say "colour", the model hears you clearly and writes "color" because American spelling dominates the text speech models learn from.

Your accent doesn't change that. A speaker from Leeds and a speaker from Boston get the same American spelling by default when **Spoken language** is left on **Automatic**. Switching to **English (UK)** tells EnviousWispr to convert [the everyday British and American spelling differences](https://en.wikipedia.org/wiki/American_and_British_English_spelling_differences) right after transcription.

## How to switch to British spelling

1. **Open the language list.** Click the menu bar icon and choose **Open EnviousWispr**, then go to **Dictation Settings** > **Engine**. Click the button on the **Spoken language** row (it shows **Automatic** until you pick a language).
2. **Choose English (UK).** Select **English (UK)** right under English. Its subtitle reads "British spelling: colour, organise, centre".
3. **Dictate a test sentence.** Say "the colour of the organisation's centre", and it comes back with British spelling straight away.

That handles live dictation whether AI polish is on or off. [Transcribe a File](/features/file-transcription/) has its own picker: in the **Transcription** step, choose **English (UK)** under **Language of this file**.

## What changes and what stays untouched

The converter handles everyday spelling families: `-our` words (colour, favourite), `-re` words (centre), `-ise` words (organise), and doubled consonants (travelled). A few categories follow tighter rules:

| Situation | What happens |
|---|---|
| AI polish is on | Spelling changes before polish and is checked again after, so a polish model won't quietly swap "color" back in |
| Meaning-dependent words | Kept as transcribed: program, check, practice, license, meter, story, and tire |
| A name mid-sentence | Preserved as written, so "Kennedy Center" stays "Center" (a name at the very start of a sentence or list item can still change) |
| Your custom words | Kept exactly as you saved them under **Dictionary** > **Your Words** (built-in and Vocabulary Packs entries aren't protected, so American pack defaults don't override your UK spelling) |
| Different words for the same thing | Vocabulary stays as spoken: "apartment" stays "apartment" rather than turning into "flat" |
| Spoken language on Automatic | Spelling stays in the speech model's default output |

Leaving those seven meaning-dependent words alone avoids silent mistakes. "Program" is British for software while "programme" is for television, and the app won't guess which one you meant.

## Live Preview in British English

If you use Live Preview to see words while you speak, the draft comes from a separate preview engine. On macOS 26 or later, the **Apple** preview engine uses the English (United Kingdom) language pack, which you may need to download on **Dictation Settings** > **Live Preview** first. (The **Universal** preview engine works on macOS 14+.) Live Preview is only a live draft and doesn't affect the final pasted text; see the [Live Preview page](/features/live-preview/) for details.

## Other languages and the app's own menus

Parakeet Ultra handles 25 European languages and transcribes any of them without picking one first, Cohere Large and Cohere Small cover 14 languages each, and Whisper covers 99+. EnviousWispr's own menus, settings, and messages are also available in English, German, Spanish, and French under **App Settings** > **Appearance** > **Language** (relaunch to apply; see [Sounds and Appearance](/help/sounds-and-appearance/)).

For the full language roster and setup notes, see the [Languages page](/features/languages/) and [Multi-Language Dictation](/help/multi-language-dictation/). Once you switch **Spoken language** to **English (UK)**, try dictating one quick paragraph and leave the `-or` and `-ize` fixes behind.
