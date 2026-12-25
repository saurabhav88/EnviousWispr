---
title: "Say 'Fire Emoji,' Get 🔥: Speaking Emoji in Your Dictation"
description: "A guide to adding emoji by saying their names."
topic: behind-enviouswispr
pubDate: 2026-06-10
updatedDate: 2026-12-25
tags: ["dictation", "macos", "productivity"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "dictate emoji mac"
  - "speak emoji voice to text"
  - "say emoji name"
  - "voice dictation emoji"
faqs:
  - question: "How do I dictate an emoji?"
    answer: "Say the emoji's name followed by the word 'emoji'. Say 'thumbs up emoji' and you get 👍, or 'fire emoji' and you get 🔥. The trailing word 'emoji' (or 'emoticon') tells EnviousWispr you want the symbol rather than the words. It's on by default, so there's nothing to set up."
  - question: "Will it turn normal words into emoji by mistake?"
    answer: "No. A bare word never converts. 'I got fired today' stays as text because there's no 'emoji' cue after it. Only the explicit 'name plus emoji' pattern triggers a conversion, keeping your everyday writing safe."
  - question: "How many emoji does it know?"
    answer: "More than 1,500 (1,561 entries from standard Unicode short names), plus 127 everyday synonyms like 'happy face' and 'check mark'. When two sound-alike guesses are too close to call, it leaves the text alone rather than guessing."
  - question: "Does this need AI polish or an internet connection?"
    answer: "Neither. Spoken emoji runs locally on your Mac before any AI polish and works offline. If you'd rather turn it off, open Dictation Settings > Engine and switch off Spoken emoji."
---

When you're replying in team Slack by voice, reaching for the trackpad to open the emoji picker breaks the rhythm you switched to dictation for. Dropping a 👍, a 🔥, or a ✅ into a quick update shouldn't take a keyboard shortcut and a search box.

EnviousWispr, a free dictation app for Mac, lets you speak the emoji inline. Say "thumbs up emoji," and you get 👍 right where your cursor sits.

## How it works

Say the emoji's name, then the word "emoji." That trailing cue tells EnviousWispr to insert the emoji instead of the words:

- "thumbs up emoji" becomes 👍
- "check mark emoji" becomes ✅
- "send a fire emoji" becomes "send a 🔥"
- "rocket emoji we shipped it" becomes "🚀 we shipped it"
- "happy face emoji thanks for picking up the kids" becomes "🙂 thanks for picking up the kids"

The word "emoticon" works as the cue too. And it tolerates stray punctuation from speech recognition, so "thumbs up, emoji" with a comma in the middle still gives you 👍.

## Leaving ordinary words alone

Nobody wants a dictation tool that turns "I got fired today" into a sentence with a flame in the middle.

So a bare word never converts. Without "emoji" or "emoticon" right after it, "fire" stays fire, "heart" stays heart, and "rocket" stays rocket.

EnviousWispr also stays out of the way when you're talking about emoji instead of using one. Say "the fire emoji feature is great" or "the red heart emoji category is confusing" and it recognizes the trailing noun and leaves your sentence as plain text.

## More than 1,500 names and everyday synonyms

The list holds 1,561 entries from standard Unicode short names (faces, hands, animals, food, weather, symbols, and flags), plus 127 everyday synonyms like "happy face" and "check mark" so you don't have to memorize official names.

It also catches close sound-alikes up to two letters off: saying "sod emoji" still matches "sad" and inserts 😢. If two phonetic guesses score too close together to tell apart, it leaves your words alone rather than picking the wrong emoji.

One note if you dictate in another language: the emoji list uses English names and synonyms, so non-English dictation only converts when you speak an English emoji name followed by "emoji" or "emoticon."

## Local on your Mac, before AI polish

Spoken emoji runs on your Mac using a fixed list, so it needs no AI polish, makes no network calls, and works offline. Because it runs before polish, the emoji is already in your text when the rest of the pipeline sees it. For Apple Intelligence and local Ollama models, a quick follow-up check puts back any emoji the model drops during cleanup; EG-1, hosted Ollama, and cloud polish providers keep emoji intact through their prompts.

## Turning it on or off

Spoken emoji is on by default. If you want to turn it off, click the menu bar icon, choose **Open EnviousWispr**, go to **Dictation Settings** > **Engine** (under **APPLIES TO ALL MODELS**), and switch off **Spoken emoji** (the row that reads `Say "thumbs up emoji" to type 👍.`). You can read the full command guide on the [Spoken punctuation, emoji, and start words](/help/spoken-punctuation-and-emoji/) help page.

Next time you want a 👍 in Slack or a 🙂 in a note to family, say the name and keep talking. [Download EnviousWispr free](/#download) and try saying "rocket emoji."
