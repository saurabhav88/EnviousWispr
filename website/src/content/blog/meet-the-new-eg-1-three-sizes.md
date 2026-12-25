---
title: "Meet the New EG-1: Three Sizes, So Polish Keeps Up With You"
description: "EG-1, EnviousWispr's free on-device polish model, now comes in three sizes. See what each one does, how fast it is, and which one fits your Mac."
topic: behind-enviouswispr
pubDate: 2026-11-20
updatedDate: 2026-12-25
tags: ["eg-1", "ai polish", "on-device", "macos", "dictation"]
draft: false
keywords:
  - "on-device ai polish mac"
  - "offline dictation cleanup mac"
  - "eg-1 enviouswispr"
  - "local llm dictation mac"
  - "private dictation mac"
faqs:
  - question: "Which EG-1 size should I pick?"
    answer: "Start with the one marked Best for this Mac on the AI Polish page. Macs with 32 GB or more get EG-1, 16 GB to under 32 GB get EG-1 Mini, and smaller Macs get EG-1 Micro (or EG-1 Mini for a fixed non-English language). You can switch sizes anytime; check the memory warning first."
  - question: "Does EG-1 send my text anywhere?"
    answer: "No. EG-1 runs on your Mac. Your words are cleaned up on the machine and never sent to Envious Labs or anyone else."
  - question: "Do I have to download EG-1 again?"
    answer: "If you use an eligible older full-size EG-1, EnviousWispr downloads the new full-size EG-1 on its own once setup is done. A paused upgrade can be resumed on the AI Polish page. To try Mini or Micro, download it from the AI Polish page."
---

Maybe you turned off polishing. You liked the idea of tidy text, yet waiting for it after every dictation felt slow, so you went back to raw transcripts and fixed the filler words by hand.

Three EG-1 sizes arrived in EnviousWispr 2.6.1, so our own polish model now fits more Macs. It still runs on your Mac, and it's still free.

## What EG-1 does

EG-1 runs after transcription and a first, basic cleanup. It removes leftover filler, fixes grammar and punctuation, and sorts out spots where you corrected yourself mid-sentence. Because it runs on your Mac, your words aren't sent anywhere.

## Three sizes

Open **AI Polish** in the sidebar to pick a size. Each card shows the numbers we measured:

| | EG-1 | EG-1 Mini | EG-1 Micro |
|---|---|---|---|
| Best at | Best quality | Balanced speed and quality | Smallest and fastest |
| Download | 4.7 GB | 2.1 GB | 805 MB |
| Peak memory in our tests | 5.5 GB | 2.9 GB | 1.6 GB |
| Median polish time, short dictation | 101 ms | 55 ms | 35 ms |
| English score | 97% | 96% | 92% |
| International score | 86% | 82% | 71% |

Each score is the share of answers graded a pass or a minor issue on [our own sealed test](/benchmarks/): more than 4,000 test dictations, graded by an AI judge that doesn't know which model wrote each answer. "International" covers ten languages: German, Spanish, French, Hindi, Italian, Dutch, Polish, Portuguese, Russian and Chinese. Polish times are the median across 40 short English dictations on an Apple M5 Max, so expect your own Mac to differ. We timed Mini with a slightly different chat template from the one that ships.

In plain terms:

- **EG-1** is the most accurate of the three, with the highest scores in the table. Pick it for long dictations, email and languages other than English.
- **EG-1 Mini** stays close to EG-1 on short dictations while using about half the memory.
- **EG-1 Micro** is the lightest. It suits short English dictation on a Mac with little memory to spare.

## It tells you what fits your Mac

The recommended size carries a **Best for this Mac** pill, unless it's already active and showing **In use**. That pick looks at how much memory your Mac has and the language you dictate in. Above the cards, a live readout shows how much memory your Mac is using right now ("This Mac · X of Y GB in use (Z%)"), and inside each card a two-tone bar shows your Mac's current memory plus that model size (or current memory including the running model when it's active), with an **Other apps** and **Model** key below the cards. If a size would push your Mac past 90% of its memory, the card warns you before you download it.

You aren't locked into that pick. Click any card to select it, hit **Download** on an uninstalled size, and find **Remove** (plus **Refresh** on the active size) inside each installed card's **More** menu, so you can try Micro today and switch to the full EG-1 later.

## Already using EG-1?

If you already had an eligible older full-size EG-1 installed, you don't need to do anything. Once setup is done, EnviousWispr downloads the updated full-size EG-1 automatically. Any paused upgrade can be resumed on the **AI Polish** page, while Mini and Micro are manual downloads.

## Give polishing another try

If you switched polishing off because it slowed you down, it's worth turning it back on. Open **AI Polish**, choose EG-1, and download the size marked for your Mac. Then dictate the way you normally do and see whether the cleaned-up text keeps up.

EG-1 is free under its own **EG-1 Community Model License**, runs on macOS 14 or later on Apple Silicon ([system requirements](/help/system-requirements/)), and needs no account or API key. EnviousWispr itself is free and open source under GPLv3, and you can compare all polish options in [our AI provider guide](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/). If you haven't tried it yet, you can [download it here](https://enviouswispr.com/).
