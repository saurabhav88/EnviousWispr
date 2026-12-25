---
title: "How to dictate emails on your Mac"
description: "Speak email replies on your Mac with hands-free keybinds, snippets for sign-offs, and a dictionary for names while audio stays local."
topic: writing-productivity
pubDate: 2026-03-13
updatedDate: 2026-12-25
tags: ["dictation", "email", "productivity", "privacy"]
keywords:
  - "dictate emails on mac"
  - "email dictation mac"
  - "voice to text email mac"
  - "enviouswispr email"
draft: false
author: "Saurabh Vaish"
---

At 4:45 p.m., six straightforward replies are sitting in your inbox. You already know what you want to tell each person, yet your fingers drag at the thought of typing out six polite paragraphs before you close your laptop.

Speaking those replies out loud clears the queue in a few minutes. EnviousWispr, a free Mac dictation app (open source, Apple Silicon, macOS 14 or later), turns your voice into clean text right at your cursor while keeping your audio on your Mac.

## Say the point before you polish the phrasing

When you type an email, it's tempting to draft and edit every clause at the same time. When you dictate, it's easier to name the person, give the update, and state the next step cleanly. You don't need to rehearse full sentences in your head first.

<aside class="reading-note"><strong>Pause without getting cut off</strong><p>Under <strong>Dictation Settings > Engine</strong>, <strong>Stop recording on silence</strong> is off by default. You can stop mid-sentence to check a date in your calendar without the mic shutting off.</p></aside>

## From spoken take to finished reply

Suppose you need to push a project review back a day for a stakeholder named Nina and drop your sign-off at the end. EnviousWispr pastes into whichever field currently has focus, so you dictate into the Subject box first if you want a spoken subject line, then click into the message body and say:

> Hi Nina, quick update on the Q2 timeline, we need one extra day to finish the vendor cost check so Thursday afternoon won't work anymore, wait actually let's move our review to Friday at 10 a.m. if that still fits your calendar, backslash my signature

And this is the message body that pastes into Mail or Gmail beneath your Subject line:

<div class="email-example">
<span class="example-label">Pasted reply</span>
<div class="example-subject">Subject <strong>Moving Thursday's review to Friday morning</strong></div>
<p>Hi Nina,</p>
<p>Quick update on the Q2 timeline: we need one extra day to finish the vendor cost check, so let's move our review to Friday at 10 a.m. if that still fits your calendar.</p>
<p>Thanks,<br>Jordan Lee</p>
</div>

Notice that you don't have to stop and retype when you change your mind mid-sentence, and your saved signature expands verbatim right at the end.

## Speak quick replies or longer updates

Click into your compose box in Apple Mail, Gmail, or Outlook and use your **keybind** (default **Right Option**):

- **Short replies:** Hold Right Option in **Push to Talk**, speak your message, and let go to paste.
- **Longer emails:** Lock hands-free recording by double-pressing your keybind within half a second, or by holding a standalone modifier keybind and pressing **Space**. You can speak for up to an hour (with a one-minute warning) and press the keybind once when you're done. See [Hands-Free Mode (Long Dictation)](/help/hands-free-mode-long-dictation/).
- **Sign-offs and links:** Save addresses, booking URLs, or email signatures under **Snippets** behind the `backslash` keyword (like `backslash my email` or `backslash my signature`). **AI Polish** never rewrites saved snippet text, so line breaks and links paste exactly as you wrote them. See [Using Snippets](/help/using-snippets/).

## One quick read before hitting Send

Give the finished message one scan for names, dates, and tone before you click Send. When a colleague's name or internal project term comes out wrong, fix it once right in the email, or highlight the word and press **Control Shift W** to save it via **Quick Add** to **Dictionary > Your Words**. EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) can also pick up fixes you make directly inside pasted text, so you don't keep correcting the same name tomorrow. See [Adding a Word From Your Selection](/help/adding-a-word-from-your-selection/) if you use Quick Add often.

## Where your audio and text go

EnviousWispr transcribes your speech locally on your Mac on every setting, so your voice audio never leaves your computer. Local polish options (off, **EG-1**, **S1-mini**, **Apple Intelligence** on macOS 26+, or a downloaded **Ollama** model) keep that dictation's text on your Mac too. If you opt into a cloud provider (**OpenAI** with an eligible ChatGPT Plus or Pro plan or API key, **Gemini** or **Claude** with your own API key, or a hosted **Ollama** model under your Ollama sign-in), that dictation's text, cleanup instructions, applicable custom words, and the destination app name go straight from your Mac to the provider under your own account.

Read [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/), [Privacy Overview](/help/privacy-overview/), and [On-Device vs. Cloud Dictation Privacy](/blog/on-device-vs-cloud-dictation-privacy/) before picking what fits your inbox.

If you're new to dictating mail, try knocking out one low-stakes follow-up today instead of changing your whole routine at once. Follow [Your First Dictation](/help/your-first-dictation/) or the [Mac setup guide](/blog/getting-started-enviouswispr-under-2-minutes/) to get started.
