---
title: "How to Dictate Version Numbers, Ports and Slash Commands"
description: "Say localhost colon three thousand and get localhost:3000. What to say for versions, IPs, ports, dashed dates and slash commands."
topic: writing-productivity
pubDate: 2026-09-28
updatedDate: 2026-12-25
tags: ["dictation", "developers", "macos", "productivity"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "dictate version number"
  - "dictate slash command"
  - "voice to text localhost"
  - "dictate ip address mac"
  - "speech to text technical terms"
faqs:
  - question: "How do I dictate a version number like 2.5.0?"
    answer: "In EnviousWispr, a free dictation app for Mac, say \"version two point five point zero\" (or use \"dot\" instead of \"point\") and it writes version 2.5.0. The spoken dots between digits join into one version string."
  - question: "Can I dictate localhost and a port number?"
    answer: "Yes. Say \"localhost colon three thousand\" and EnviousWispr writes localhost:3000. IP addresses work the same way: \"one nine two dot one six eight dot one dot one\" becomes 192.168.1.1."
  - question: "How do I dictate a slash command such as /clear?"
    answer: "Say \"slash clear\" and you get /clear, even with Spoken punctuation switched off. \"command is slash wfp\" gives command is /wfp, with the space kept. Ordinary phrases like \"slash the budget\" stay as words, though some verb uses such as \"slash prices\" can still become a symbol."
  - question: "Is this formatting done in the cloud?"
    answer: "No. Number, port, URL, and slash formatting runs automatically on your Mac before AI polish. Transcription and local polish models (Apple Intelligence on macOS 26+, EG-1, S1-mini, and downloaded Ollama) stay on your Mac too. Remote polish sends text directly to OpenAI (ChatGPT Plus/Pro plan or API key), Gemini, Claude, or hosted Ollama."
---

You're logging a bug report or changelog note and dictate `v2.6.4`, `localhost:3000`, `192.168.1.10`, and `/commit` between sentences, only to watch speech recognition spell out "two point six point four" and force your hands back onto the keyboard.

EnviousWispr, a free Mac dictation app, formats technical tokens right on your Mac before any AI polish runs, so versions, ports, IPs, URLs, and slash commands land ready to paste.

## The quick reference

| You say | You get |
|---|---|
| "version two point five point zero" | version 2.5.0 |
| "localhost colon three thousand" | localhost:3000 |
| "one nine two dot one six eight dot one dot one" | 192.168.1.1 |
| "twenty twenty six dash nine dash twenty six" | 2026-09-26 |
| "S dash one" | S-1 |
| "slash clear" | /clear |
| "command is slash wfp" | command is /wfp |
| "pros slash cons" | pros/cons |
| "john dot smith at gmail dot com" | john.smith@gmail.com |
| "docs dot example dot com" | docs.example.com |

See [Numbers, Dates and Times](/help/numbers-dates-and-times/) and [Spoken Punctuation, Emoji and Start Words](/help/spoken-punctuation-and-emoji/) for the complete rule list.

## Versions, dashed codes, and dates

You can use either `"point"` or `"dot"` between digits for version strings (`version 2.5.0`), and major/minor pairs like `"Python three point twelve"` format cleanly as `Python 3.12` (so you don't end up hunting down a stray space like `"2.5. 0"` in a [Semantic Versioning](https://semver.org/) tag). Spoken hyphens join letter-digit identifiers too, turning `"S dash one"` into `S-1` or `"E G dash one"` into `EG-1`.

Dates follow how you phrase them: `"twenty twenty six dash nine dash twenty six"` writes `2026-09-26`, while `"july eleventh twenty twenty six"` writes `July 11, 2026`.

## Ports, IPs, links, and emails

Saying `"localhost colon three thousand"` joins the host and port into `localhost:3000`, and spoken dots join octets into `192.168.1.1`. Multi-dot hosts and standard domains (`.com`, `.org`, `.net`, `.io`, as well as country-code domains like `google.co.uk`) come out without spaces, and spoken emails like `"john dot smith at gmail dot com"` format into `john.smith@gmail.com`.

## Slash commands and what it won't guess

EnviousWispr formats slash commands even when **Spoken punctuation** is off (its default under **Dictation Settings** > **Engine**). `"slash clear"` writes `/clear`, `"command is slash wfp"` keeps the space before `/wfp`, and `"pros slash cons"` writes `pros/cons`, while ordinary phrases like `"slash the budget"` stay words. Verb phrases like `"slash prices"` can still turn into `/prices` because the app can't always tell a verb from a command name. A backslash (`\`) is separate: it needs **Spoken punctuation** turned on, and English has no start word.

When a spoken number is genuinely ambiguous, EnviousWispr leaves it in words for you or AI polish to settle. `"Meet at one twenty"` could be a time and `"paid one twenty"` is money, so leaving `"one twenty"` alone avoids silently writing the wrong value into a config file.

## Team tools and library names

For internal tool names, package spellings, or coworkers' names, add them under **Dictionary** > **Your Words** (with **Enable Dictionary** on). If you fix a misheard word right in the pasted text, the [Self-Learning Dictionary](/help/self-learning-dictionary/) can save that spelling locally in supported apps when Accessibility permission is granted.

## Where formatting and AI polish run

All of this formatting happens on your Mac automatically before AI polish runs. If AI polish is off or skipped, the formatted text pastes as is; if AI polish runs successfully, the model may still reword numbers or symbols. Outside English, links, emails, and specific local-word patterns also work in French, Spanish, Polish, Dutch, German, Russian, Portuguese, and Italian (see [Numbers, Dates and Times](/help/numbers-dates-and-times/) for exact language coverage).

Your voice audio always stays on your Mac. Local polish options (**Apple Intelligence** on macOS 26+ when turned on, **EG-1**, **S1-mini**, and Ollama models downloaded to your Mac) stay on your device too. Remote polish sends only text directly from your Mac to OpenAI (via your [ChatGPT Plus or Pro plan](/help/using-your-chatgpt-plan-for-ai-polish/) or API key), Gemini, Claude, or a hosted Ollama model; read [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) for details.

For the full overview, check [Smart Formatting](/features/smart-formatting/), or see [How to Dictate Code Reviews and PR Descriptions on Mac](/blog/dictation-for-developers-code-reviews/) for pull request workflows.
