---
title: "On-Device Mac Dictation for Healthcare Charting"
description: "How clinicians use local Mac dictation for SOAP notes, referrals, and discharge summaries while keeping patient audio on their Mac."
topic: privacy-offline
pubDate: 2026-04-30
updatedDate: 2026-12-20
tags: ["healthcare", "dictation", "privacy", "charting", "hipaa"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "medical dictation mac offline"
  - "on-device clinical dictation"
  - "private soap note dictation"
  - "healthcare voice to text mac"
faqs:
  - question: "Does EnviousWispr make my clinic HIPAA compliant?"
    answer: "No. EnviousWispr is a free local dictation app, not a compliance certification or an EMR. Patient audio always stays on your Mac, and clinical text stays on your Mac during polish only when AI Polish is off or an on-Mac model is selected, while your clinic still manages its EMR, BAA obligations, access controls, screen lock, and local History."
  - question: "Does patient audio ever leave my Mac?"
    answer: "No. All four speech models run on Apple Silicon on your Mac. During dictation, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. Separately, Save dictation recordings is on by default so playback recordings stay in History until you delete them or change App Settings > Recordings."
  - question: "Which AI Polish options keep clinical text on my Mac?"
    answer: "Apple Intelligence (on macOS 26 or later with Apple Intelligence turned on), EG-1 in all three sizes, S1-mini, and Ollama models you download to your Mac all process text locally. You can also turn AI Polish off and rely on local filler removal, formatting, and your dictionary."
  - question: "Can EnviousWispr learn specialized drug names and clinical terms?"
    answer: "Yes. You can turn on the Medical vocabulary pack, add terms in Dictionary under Your Words, highlight a word and press Control Shift W to open Quick Add, or fix a misheard spelling inside a supported pasted field so the local Self-Learning Dictionary can learn it."
---

Clinical documentation often outlasts the clinic day. Between SOAP notes, referral letters, and discharge summaries, typing every entry slows you down right when you want to finish and go home.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/). Click into an EMR field, hold a keybind, speak your note, and release. Speech recognition runs on your Mac, and EnviousWispr delivers the text to the field where your cursor was when recording started.

## Why clinics look for a local alternative

Legacy medical dictation software works well, yet often brings per-clinician annual fees and vendor lock-in. Cloud dictation tools upload patient names, visit details, and background room audio to remote servers. Built-in Mac dictation also routes audio off-device in some setups and lacks custom clinical dictionaries or reusable templates.

If you are weighing categories neutrally across cost and architecture, see [compare dictation tools](/compare/).

## Where the privacy boundary sits

All four speech models run directly on your Mac. Parakeet Ultra covers 25 European languages, Cohere Large and Cohere Small cover 14, and Whisper Large v3 Turbo runs via `transcribe.cpp` across 99+ languages. With Parakeet Ultra, short notes transcribe in under a second, while optional AI polish adds time that scales with length. Once models finish downloading, dictation works offline in basement exam rooms, rural clinics, or restricted hospital networks.

Here is the honest line between software architecture and healthcare compliance:

- **Patient audio stays on your Mac:** During recording, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. Separately, **Save dictation recordings** is on by default so playback recordings stay in **History** until you delete them or change **App Settings** > **Recordings**.
- **Clinical text depends on your polish choice:** Patient audio never leaves your Mac. Clinical text stays on your Mac during polish only when **Enable AI Polish** is off or you select an on-Mac model. Those on-Mac models are **EG-1**, **Apple Intelligence** on macOS 26+ with Apple Intelligence turned on, **S1-mini**, or a downloaded **Ollama** model.
- **No HIPAA or BAA claim:** EnviousWispr is a local dictation app, not HIPAA certification, SOC 2 attestation, or an EMR. Your clinic manages its EMR, BAA obligations ([HHS cloud computing guidance](https://www.hhs.gov/hipaa/for-professionals/special-topics/health-information-technology/cloud-computing/index.html)), access controls, screen lock, spoken privacy, and clearing local **History** and recordings.
- **Optional diagnostics:** Anonymous usage and crash diagnostics contain no audio or dictated words and can be switched off under **App Settings** > **Privacy**. See [Privacy Overview](/help/privacy-overview/).

## Charting workflows: SOAP notes, referrals, and discharge summaries

With Accessibility permission granted, EnviousWispr aims for the field where your cursor sat when you began speaking, inside web EMRs and Mac clients alike. For a successful clipboard paste into a local app, **Restore clipboard after paste** normally puts your previous clipboard back. If a field refuses paste, EnviousWispr leaves your text on the clipboard and notifies you, though a few custom apps do not confirm missed pastes.

### SOAP notes

Click into an assessment field, hold your keybind, and speak naturally:

> "58-year-old female with two weeks of exertional dyspnea, denies chest pain or fever. Exam shows bilateral lower extremity edema and a new S3 gallop. EKG shows new left bundle branch block; BNP is 1,400. Likely new heart failure with reduced ejection fraction. Starting guideline-directed therapy and referring to cardiology for echocardiogram. Follow up in two weeks."

Local cleanup removes filler words, formats numbers and dates, and lands readable chart notes ready to review.

### Referrals and discharge summaries

For referral letters, speak the greeting, clinical summary, question, and sign-off in one pass. For longer discharge summaries covering hospital course and medications, double-press your keybind in Push to Talk to lock hands-free mode. You can also switch to Toggle mode and record for up to one hour per session.

## Clinical terms: Custom Words and Self-Learning Dictionary

One honest trade-off: EnviousWispr does not ship specialty-tuned medical acoustic models like legacy medical suites. General models handle standard phrasing well, while rare drug names benefit from quick setup:

1. **Vocabulary Packs:** Turn on **Medical** and **Names** under **Dictionary** > **Vocabulary Packs**.
2. **Your Words and Quick Add:** Add clinic drugs or acronyms in **Dictionary** > **Your Words**. You can also highlight a misheard term in a readable app and press **Control Shift W** to open the **Quick Add** confirmation panel.
3. **Self-Learning Dictionary:** Fix a misheard word inside a field that shares edits via Accessibility. EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) **can** then learn both the spelling and mishearing locally on your Mac.

## Repeatable templates with Snippets

Under **Snippets**, save normal-exam blocks, patient instructions, or referral closings behind `backslash` plus a trigger. Live fill-ins like `{{date}}`, `{{time}}`, and `{{clipboard}}` insert current values, and AI Polish leaves saved snippet text untouched word for word. See [Using Snippets](/help/using-snippets/).

## Choosing an AI Polish option for clinical notes

You can turn **Enable AI Polish** off and rely purely on local filler cleanup, formatting, and your dictionary. If you keep AI Polish on, pick an option that matches your clinic's rules:

| Option | Where clinical text goes | Notes for clinics |
|---|---|---|
| **AI Polish off** | Stays on your Mac | Runs local filler removal, numbers/dates, and custom words only |
| **EG-1** | Stays on your Mac | Free download in three sizes for macOS 14+ with a **Best for this Mac** badge |
| **Apple Intelligence** | Stays on your Mac | Free and built into macOS 26+ when Apple Intelligence is turned on; older macOS skips to local basic cleanup |
| **S1-mini** | Stays on your Mac | Free ~484 MB download for macOS 14+ with Tone, Structure, and Context controls |
| **Ollama (downloaded)** | Stays on your Mac | Free local models pulled directly to your Mac |
| **Ollama (hosted)** | Ollama's servers | Listed separately; sends clinical text to Ollama and requires sign-in |
| **OpenAI, Gemini, Claude** | Provider's servers | Opt-in; sends clinical text straight to that provider. OpenAI works with an eligible ChatGPT Plus or Pro plan or your own API key, and Gemini and Claude use your own API key. |

Avoid any cloud polish route unless your organization explicitly approves and covers that provider.

You can [download EnviousWispr free](/#download), grant Microphone and Accessibility permissions, and test a note in your EMR with no account or per-seat license.
