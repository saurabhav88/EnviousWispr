---
title: "How Spoken Dates, Numbers, and Emails Turn Into Typed Text"
description: "Turn spoken dates, numbers, and addresses into readable text."
topic: behind-enviouswispr
pubDate: 2026-06-08
updatedDate: 2026-12-27
tags: ["dictation", "macos", "productivity", "ai-polish"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "voice to text formatting"
  - "dictate numbers and dates"
  - "dictate email address"
  - "dictate phone number"
  - "spoken numbers to digits"
faqs:
  - question: "Does EnviousWispr turn spoken numbers into digits?"
    answer: "Yes. Say 'seventy eight thousand five hundred forty seven' and you get '78,547', with the comma placed for you. Decimals, ordinals like '73rd', percentages, and currency such as '$50.30' work the same way. Small numbers one through nine stay as words in ordinary prose under standard style."
  - question: "Can I dictate an email address or a website?"
    answer: "Yes. Say 'casey at proton dot me' and you get 'casey@proton.me'. Say 'stackoverflow dot io slash blog' and you get 'stackoverflow.io/blog'. A first and last name can combine into one address, so 'John Smith at gmail dot com' becomes 'johnsmith@gmail.com'. EnviousWispr tries to tell an address apart from a sentence about a website, and it can't hear a dot or an initial you don't say."
  - question: "Do I need AI polish turned on for this?"
    answer: "No. Numbers, dates, and addresses format locally on your Mac before AI polish runs, and they're on by default in English. If polish is off or hits an error, that formatted text is what pastes. When AI polish runs, it can still reword the result."
  - question: "What if a phrase is ambiguous?"
    answer: "When a phrase could mean more than one thing, EnviousWispr leaves it alone rather than guessing wrong. Idiomatic times like 'quarter past five' stay as words, and loose phrases like 'one twenty' stay untouched so you or AI polish can decide what you meant."
---

You say "march fifteenth twenty twenty six," and what you usually get is exactly that: the words, spelled out, waiting for you to fix them into "March 15, 2026." Dictation handles the talking and leaves you the cleanup.

EnviousWispr, a free dictation app for Mac, handles that cleanup before you paste. When you speak a number, a date, a price, an email, or a web address, it writes it the way you would have typed it, locally on your Mac, with nothing to turn on first.

## Numbers, money, and percentages

Spoken numbers turn into digits with commas, decimals, and ordinal endings placed for you. In ordinary English prose, numbers one through nine stay spelled out as words while ten and up become digits, except in street addresses, money, percentages, ages, and units.

| You say | You get |
|---|---|
| "ninety four" | 94 |
| "seventy eight thousand five hundred forty seven" | 78,547 |
| "three point one four" | 3.14 |
| "thirty point six zero" | 30.60 |
| "seventy third" | 73rd |
| "six thousand two hundred thirty nine dollars" | $6,239 |
| "fifty dollars and thirty cents" | $50.30 |
| "eighty million dollars" | $80 million |
| "twenty one percent" | 21% |
| "nine percent" | 9% |

Dollars show two decimal places when cents are spoken (`$50.30`), and large amounts keep their magnitude word (`$80 million`) instead of expanding into a string of zeros.

## Dates, years, and times

| You say | You get |
|---|---|
| "march fifteenth" | March 15 |
| "march fifteenth twenty twenty six" | March 15, 2026 |
| "january twenty eighth two thousand twenty one" | January 28, 2021 |
| "four slash six slash two thousand twenty one" | 4/6/2021 |
| "nineteen eighty seven" | 1987 |
| "twenty twenty six" | 2026 |
| "twenty oh six" | 2006 |
| "ten thirty a m" | 10:30 AM |
| "six fifty p m" | 6:50 PM |
| "ten o'clock" | 10:00 |

Idiomatic times like "quarter past five" and "half past three" stay as words on purpose, because turning them into "5:15" or "3:30" changes how your sentence reads.

## Phone numbers, emails, and web addresses

| You say | You get |
|---|---|
| "eight two four six one nine six one seven five" | 824-619-6175 |
| "call me at 212 five five five zero one four seven" | call me at 212-555-0147 |
| "casey at proton dot me" | casey@proton.me |
| "hello at northwind dot com" | hello@northwind.com |
| "John Smith at gmail dot com" | johnsmith@gmail.com |
| "riley at gmail dot com" | riley@gmail.com |
| "github dot io" | github.io |
| "stackoverflow dot io slash blog" | stackoverflow.io/blog |
| "w w w dot example dot com" | www.example.com |

Spoken "oh" reads as zero in phone numbers, and mixing digits with spoken words in the same number still formats cleanly. Email and web formatting looks for common endings (like `.com`, `.org`, `.net`, `.io`, and supported country codes) instead of every two-letter word, so a sentence like "meet me at noon" never turns into an address. For email addresses, the app also checks the name and the words around it, so a sentence like "Watch Harry Potter at northwind dot com" keeps its "at". This works with AI polish on or off. EnviousWispr can't hear a dot or an initial you don't say, so check addresses before you send.

## Addresses, slash commands, and spoken punctuation

Full English US street addresses (house number through state and ZIP code) format with digits and commas automatically, like `9 High Plains Road, Shelton, Connecticut 06484`. Spoken slash commands such as `/clear` and `pros/cons` also work out of the box. If you dictate code, see [dictating version numbers, ports, and slash commands](/blog/dictate-version-numbers-ports-slash-commands-mac/) or [Smart Formatting](/features/smart-formatting/).

For punctuation marks, brackets, quotes, symbols, and `backslash`, open **Dictation Settings** > **Engine** and switch on **Spoken punctuation** (off by default). In English, commands work on their own (`"hello comma world period"` becomes `"hello, world."`), and **Configure…** lets you set an optional English start word or toggle **English: say "period" for a dot**. Seven other languages use a start word by default so ordinary nouns don't turn into marks: German (**Diktiere**), French (**Place**), Spanish (**Añade**), Italian (**Metti**), Polish (**Dyktuj**), Russian (**Вставить**), and Portuguese (**Escreva**). **Dictation Settings** > **Engine** also holds **Casual mode** (drops the final period at the end of a dictation) and **Spoken emoji** (`"thumbs up emoji"` -> 👍). See [Spoken punctuation, emoji, and start words](/help/spoken-punctuation-and-emoji/) for every command.

English has the broadest number-word rules, while dictations in other languages still tidy emails (including accented names), web links, dashed codes, version and IP numbers, unpadded dates, and targeted phone, time, and percent patterns. Full details live in [Numbers, Dates and Times](/help/numbers-dates-and-times/).

## Leaving ambiguous phrases alone and running before AI polish

When a phrase could mean two things, EnviousWispr leaves it as you said it. "There were one twenty people there" and "let's meet at one twenty" stay words because "one twenty" could be a count, a time, or a dollar amount.

All of this formatting runs locally on your Mac before AI polish. That keeps it fast and means it still works if you turn AI polish off or dictate [completely offline](/blog/macos-dictation-offline-private/), whether you're writing [quick emails](/blog/dictate-emails-speed-of-thought/) or long notes. If polish is off or hits an error, the formatted text is what gets pasted; if [AI polish](/blog/on-device-dictation-polishing-small-models/) runs, it can still reword the result. In [our formatting tests](/help/how-we-test-enviouswispr/), this pass hit a 99.7% exact match across 2,064 English test cases.

[Download EnviousWispr free](/#download), dictate a sentence with a date and a dollar amount, and skip the cleanup pass.
