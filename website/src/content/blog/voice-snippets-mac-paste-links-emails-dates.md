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
    answer: "No. EnviousWispr pastes saved snippet text word for word with line breaks preserved. Only dynamic fill-ins like {{date}}, {{time}}, and {{clipboard}} expand first, while the rest of your sentence around the snippet still gets polished normally."
  - question: "What happens if I say a trigger phrase without the keyword?"
    answer: "Nothing expands. Saying 'Can you send me my email?' without saying your keyword (backslash by default) pastes 'my email' as ordinary dictated words."
  - question: "Can I import snippets from a CSV file or another dictation app?"
    answer: "Yes. Under Snippets, Import accepts an exported EnviousWispr file, a CSV with trigger and text columns, a pasted list (one per line), or snippets from supported other dictation apps on the same Mac. You can review and uncheck entries before saving."
  - question: "Do dynamic date and clipboard snippets update when I speak them?"
    answer: "Yes. Fill-ins such as {{date}}, {{time}}, and {{clipboard}} are resolved at the moment you dictate, using your Mac's current language, time zone, and plain-text clipboard."
---

Spelling out an email address, a calendar booking link, or a multi-line signature by voice takes longer than typing it. **EnviousWispr** is a free, open-source (**GPLv3**) dictation app for Apple Silicon Macs (macOS 14 or later, plus a separate Android app), and its **Snippets** feature drops exact saved text into any app the moment you say a keyword and trigger.

No memorized keyboard shortcuts, and no fighting speech recognition over dots, hyphens, or URL slugs.

## Speak saved text with a trigger keyword

Every snippet stays dormant until you say your keyword right before the trigger name. By default, that keyword is `backslash`, chosen because it rarely comes up in ordinary conversation (and you can change it at the top of **Snippets** in the sidebar; clearing the field restores `backslash`).

Say this out loud:

> Feel free to email me at **backslash my email** any time.

EnviousWispr pastes:

> Feel free to email me at john.doe@example.com any time.

Say `"Can you send me my email from that form?"` without `backslash` first, and nothing expands. The words `"my email"` pass through like any normal dictation. If you say `backslash` followed by words that do not match any saved snippet, nothing fires either, and in English with **Spoken punctuation** turned on, an unmatched `backslash` writes `\`. Trigger matching ignores capitals and trailing punctuation.

To create your own, open **Snippets** in the sidebar, click **Add snippet**, type the spoken phrase under **Snippet** and the output under **Expands to**, then click **Save**. EnviousWispr keeps triggers unambiguous: a snippet cannot be empty, and two snippets cannot share the same spoken trigger.

## Why AI Polish leaves snippet text untouched

Even when AI Polish is active (whether on-device with **EG-1**, **S1-mini**, **Apple Intelligence**, or a **downloaded Ollama model**, or via a **hosted Ollama model** or cloud API), your saved snippet text is pasted verbatim.

EnviousWispr keeps line breaks intact for multi-line signatures or canned replies, skips the mid-sentence spacing and capitalization tidy-up on dictations containing a snippet, and strips the stray full stop speech engines add when you dictate a standalone snippet like an email address into an empty search box. Everything you dictate around the snippet still gets polished as normal.

## Try the starter snippets or drop in dates, times, and links

To let you test right away, EnviousWispr includes six starter examples tagged **Example** (set up for a fictional John Doe). Replace his details with yours and save, or delete any you do not want (deleted examples stay gone):

| Say | You get |
| --- | --- |
| `backslash my email` | `john.doe@example.com` |
| `backslash my phone` | `(555) 010-4477` |
| `backslash my address` | `1600 Example Way, Suite 200, Springfield, IL 62704` |
| `backslash my calendar` | `https://cal.example.com/john-doe` |
| `backslash my signature` | `Thanks so much. John Doe, Product at Example Co.` |
| `backslash my intro` | `Hi, I'm John Doe. I lead product at Example Co, and I'm happy to help however I can.` |

You can also insert three live fill-ins inside **Expands to** using the **Today's date**, **Time now**, and **Last copied** buttons (capitalization does not matter):

- **`{{date}}`** pastes today's date in your Mac's language and time zone (for example, `Sep 17, 2026`).
- **`{{time}}`** pastes the current time (for example, `2:45 PM`).
- **`{{clipboard}}`** pastes the plain text currently on your Mac clipboard.

A support or logging snippet like `Filed {{date}} at {{time}}. Link: {{clipboard}}` expands with fresh values every time you say its trigger. If the clipboard holds no plain text when `{{clipboard}}` runs, it inserts nothing (or falls back to your spoken words if nothing else was said). Other placeholder formats such as `{{cursor}}` or custom date tokens remain literal text.

## Back up or import from CSV, text, or other apps

Moving snippets to a new Mac or bringing an existing library over takes a few clicks in **Snippets**:

- **Export** saves all of your snippets and your keyword to a backup file (it refuses to overwrite EnviousWispr's own internal snippets file).
- **Import** brings snippets in from four sources: an exported EnviousWispr backup file, a **CSV** with a trigger column and a text column, a **pasted list** (one per line using `=`, a tab, an arrow, or a comma), or supported **other dictation apps** already on the same Mac.

Before anything saves, you see a review list where duplicates already in EnviousWispr are marked and skipped, and you can uncheck anything you want to leave behind. Importing never overwrites your chosen keyword, and supported date, time, and clipboard placeholders from imported entries stay live while unsupported placeholders are skipped and counted.

See full details and edge cases in the [Using Snippets help guide](/help/using-snippets/), explore the [Snippets feature overview](/features/snippets/), or pair snippets with [Adding Custom Words](/help/adding-custom-words/) for names and jargon.
