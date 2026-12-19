---
title: "Voice Snippets on Mac: Paste Links, Emails, and Dates"
description: "Say a keyword and a trigger in EnviousWispr to drop exact emails, links, signatures, dates, or clipboard text without AI Polish rewriting a character."
topic: writing-productivity
pubDate: 2026-12-19
tags: ["snippets", "text expansion", "productivity", "dictation", "macos"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "voice snippets mac"
  - "dictation text expansion"
  - "paste email by voice mac"
  - "enviouswispr snippets"
  - "voice shortcuts mac"
faqs:
  - question: "Will AI Polish change my saved email address, link, or signature?"
    answer: "No. EnviousWispr keeps saved snippet text word for word with line breaks preserved. Only dynamic fill-ins like {{date}}, {{time}}, and {{clipboard}} expand first, while the rest of your sentence around the snippet still gets polished normally."
  - question: "What happens if I say a trigger phrase without the keyword?"
    answer: "Nothing expands. Saying 'Can you send me my email?' without saying your keyword (backslash by default) leaves 'my email' as ordinary dictated words."
  - question: "Can I import snippets from a CSV file or another dictation app?"
    answer: "Yes. Under Snippets, Import accepts an exported EnviousWispr file, a CSV with trigger and text columns, a pasted list (one per line), or snippets from supported other dictation apps on the same Mac. You can review and uncheck entries before saving."
  - question: "Do dynamic date and clipboard snippets update when I speak them?"
    answer: "Yes. Fill-ins such as {{date}}, {{time}}, and {{clipboard}} resolve at the moment you dictate, using your Mac's current language, time zone, and plain-text clipboard."
---

Spelling out an email address, a calendar booking link, or a multi-line signature by voice takes longer than typing it.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs on macOS 14 Sonoma or later, licensed under GPLv3, with a separate free Android app. In the Mac app, **Snippets** expands saved text in your dictation and follows your usual paste and clipboard settings when you say a keyword and trigger.

No memorized keyboard shortcuts, and no fighting speech recognition over dots, hyphens, or URL slugs.

## Speak saved text with a trigger keyword

Every snippet stays dormant until you say your keyword right before the trigger name. By default, that keyword is `backslash`, chosen because it rarely comes up in ordinary speech. Change it anytime at the top of **Snippets** in the sidebar. Clearing the field puts `backslash` back.

Say this out loud:

> Feel free to email me at **backslash my email** any time.

EnviousWispr produces:

> Feel free to email me at john.doe@example.com any time.

Say `"Can you send me my email from that form?"` without `backslash` first, and nothing expands. The words `"my email"` pass through like normal dictation. Saying `backslash` before words that match no saved snippet fires nothing either. In English with **Spoken punctuation** on, an unmatched `backslash` writes `\`. Trigger matching ignores capitals and trailing punctuation.

To create your own, open **Snippets** in the sidebar and click **Add snippet**. Type the spoken phrase under **Snippet** and the output under **Expands to**, then click **Save**. A snippet cannot be empty, and two snippets cannot share the same spoken trigger.

## Why AI Polish leaves snippet text untouched

Even when AI Polish is active, your saved snippet text stays verbatim. That holds for local models like EG-1, S1-mini, Apple Intelligence, and downloaded Ollama models, as well as hosted Ollama models, OpenAI, Gemini, and Claude.

EnviousWispr preserves line breaks for multi-line signatures and canned replies. On dictations that expand a snippet, it skips cursor spacing and capitalization tidy-up so nothing alters your saved text. It also drops the stray period speech engines add to a standalone snippet like an email address. Everything you dictate around the snippet still gets polished normally.

## Starter snippets and live dates, times, and links

EnviousWispr includes six starter examples tagged **Example** for a fictional John Doe so you can test right away. Open one to swap in your details and save, or delete any you do not want. Deleted examples stay deleted.

| Say | You get |
| --- | --- |
| `backslash my email` | `john.doe@example.com` |
| `backslash my phone` | `(555) 010-4477` |
| `backslash my address` | `1600 Example Way, Suite 200, Springfield, IL 62704` |
| `backslash my calendar` | `https://cal.example.com/john-doe` |
| `backslash my signature` | `Thanks so much. John Doe, Product at Example Co.` |
| `backslash my intro` | `Hi, I'm John Doe. I lead product at Example Co, and I'm happy to help however I can.` |

You can also insert three live fill-ins inside **Expands to** using **Today's date**, **Time now**, and **Last copied**. Capitalization inside the braces does not matter:

- **`{{date}}`** resolves to today's date in your Mac's language and time zone, like `Sep 17, 2026`.
- **`{{time}}`** resolves to the current time, like `2:45 PM`.
- **`{{clipboard}}`** resolves to the plain text currently on your Mac clipboard.

A logging snippet like `Filed {{date}} at {{time}}. Link: {{clipboard}}` expands with fresh values whenever you say its trigger. If your clipboard holds no plain text when `{{clipboard}}` runs, it inserts nothing, or falls back to your spoken words if nothing else was said. Other placeholder formats such as `{{cursor}}` or custom date tokens stay literal text.

## Back up or import from CSV, text, or other apps

Moving snippets to a new Mac or bringing an existing library over takes a few clicks in **Snippets**.

- **Export** saves all of your snippets and your keyword to a backup file. It refuses to overwrite EnviousWispr's own internal snippets file.
- **Import** accepts four sources: an exported EnviousWispr backup file, a CSV with trigger and text columns, a pasted list one per line, or snippets from supported other dictation apps on the same Mac. A pasted list separates trigger and text with `=`, a tab, an arrow, or a comma.

Before anything saves, a review list marks duplicates already in EnviousWispr and lets you uncheck entries you want to skip. Importing never changes your chosen keyword. Supported date, time, and clipboard placeholders stay live, while entries from imported snippet libraries containing unsupported placeholders are skipped and counted.

See full details and edge cases in the [Using Snippets help guide](/help/using-snippets/), explore the [Snippets feature overview](/features/snippets/), or pair snippets with [Adding Custom Words](/help/adding-custom-words/) for names and jargon.
