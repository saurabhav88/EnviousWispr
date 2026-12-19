---
title: "On-Device Mac Dictation for Healthcare Charting"
description: "How clinicians use local Mac dictation for SOAP notes, referrals, and discharge summaries without sending patient audio to cloud servers."
topic: privacy-offline
pubDate: 2026-04-30
updatedDate: 2026-12-19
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
    answer: "No. EnviousWispr is a free local dictation app, not a compliance certification or an EMR. Keeping speech recognition and optional polish on your Mac removes patient audio uploads to a dictation vendor, while your clinic still manages its EMR, BAA, access controls, screen lock, and local transcript History."
  - question: "Does patient audio ever leave my Mac?"
    answer: "No. Both speech engines run on Apple Silicon on your Mac. During dictation, EnviousWispr keeps an encrypted backup on your Mac, and once your text is saved it requests deletion of that backup. Finished transcripts stay in History on your Mac until you delete them."
  - question: "Which AI Polish options keep clinical text on my Mac?"
    answer: "Apple Intelligence (on macOS 26 or later with Apple Intelligence turned on), EG-1 in all three sizes, S1-mini, and Ollama models you download to your Mac all process text locally. You can also turn AI Polish off and rely on local filler removal, formatting, and your dictionary."
  - question: "Can EnviousWispr learn specialized drug names and clinical terms?"
    answer: "Yes. You can turn on the Medical vocabulary pack, add terms in Dictionary under Your Words, or fix a misheard spelling right inside a pasted chart note so the local Self-Learning Dictionary learns it for future notes."
---

Clinical documentation often takes longer than the visit itself. Between SOAP notes, referral letters, and discharge summaries, typing every entry wears down your pace at the end of a session.

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs running macOS 14 Sonoma or later, alongside a separate free Android app. Click into any EMR field, hold a keybind, speak your note, and release. Speech recognition runs on your Mac, and the text pastes straight where your cursor sits.

## Why legacy and cloud medical dictation create friction

Legacy medical dictation tools work, yet they bring per-clinician annual fees and vendor lock-in. Cloud dictation tools route patient names, histories, and ambient hallway sound picked up by your mic to remote servers, adding procurement and BAA overhead. Built-in Mac dictation also routes audio off-device in several setups and lacks custom clinical dictionaries or templates.

If you are weighing categories across pricing and data handling, [compare dictation tools](/compare/) breaks them down neutrally.

## Where the privacy boundary sits

EnviousWispr runs speech recognition on your Mac using **Fast (Parakeet Ultra)** for 25 European languages or **All Languages (Whisper Large v3 Turbo via `transcribe.cpp`)** for 99+ languages. Short notes transcribe in a fraction of a second, and optional AI polish adds time that scales with length. Once models are downloaded, dictation works offline in basement exam rooms, rural clinics, or locked-down hospital networks.

Here is the honest boundary between architecture and compliance:

- **Audio stays on your Mac.** EnviousWispr records locally, holds the recording in an encrypted backup on your Mac while working, and requests deletion of that backup once text is saved. Finished transcripts remain in **History** on your Mac until you delete them.
- **No HIPAA compliance claim.** EnviousWispr is a tool, not a HIPAA certification, SOC 2 attestation, or EMR replacement. Skipping cloud audio uploads removes one exposure surface and avoids adding a dictation vendor to your BAA chain. Your clinic still governs its EMR and BAA, screen locks, physical privacy while speaking aloud, and local **History** cleanup.
- **Optional telemetry switches off.** Usage and crash reports never include audio or dictated text, and both switches live under **App Settings** > **Privacy**. See [Privacy Overview](/help/privacy-overview/) for details.

## Charting workflows: SOAP notes, referrals, and discharge summaries

Because EnviousWispr pastes into whichever field has focus, it works inside web EMRs and Mac clients without EMR plugins.

### SOAP notes

Click into an assessment field, hold your keybind, and speak:

> "58-year-old female with two weeks of exertional dyspnea, denies chest pain or fever. Exam shows bilateral lower extremity edema and a new S3 gallop. EKG shows new left bundle branch block; BNP is 1,400. Likely new heart failure with reduced ejection fraction. Starting guideline-directed therapy and referring to cardiology for echocardiogram. Follow up in two weeks."

Local cleanup strips filler words, formats numbers and dates, and lands clean prose ready to review.

### Referrals and discharge summaries

For referral letters, dictate greeting, patient summary, clinical question, and sign-off in one pass. For longer discharge summaries covering admission course, hospital course, medications, and follow-up plan, double-press your keybind in Push to Talk (or switch to Toggle mode) to lock hands-free recording for up to one hour per session.

## Clinical terms: Custom Words and Self-Learning Dictionary

One honest trade-off: EnviousWispr does not ship specialty-tuned medical acoustic models like legacy medical suites. General models handle common clinical phrasing well, while rare drug names and uncommon procedures benefit from dictionary setup under **Dictionary**:

1. **Vocabulary Packs:** Turn on **Medical** (and **Names** if needed) under **Dictionary** > **Vocabulary Packs**.
2. **Your Words and Quick Add:** Add clinic medications or acronyms in **Dictionary** > **Your Words**, or highlight a misheard term anywhere on your Mac and press **Control Shift W**.
3. **Self-Learning Dictionary:** Correct a misheard term right inside a pasted chart note, and the local [Self-Learning Dictionary](/help/self-learning-dictionary/) saves both the spelling and mishearing on your Mac. On future notes, a local word check checks sentence context before swapping.

## Repeatable templates with Snippets

Under **Snippets**, store normal-exam blocks, follow-up instructions, or referral closings behind `backslash` (the default keyword) plus a trigger. Add `{{date}}`, `{{time}}`, or `{{clipboard}}` fill-ins where helpful. AI Polish leaves saved snippet text untouched word for word. See [Using Snippets](/help/using-snippets/).

## Keeping AI Polish local on your Mac

Local deterministic cleanup strips fillers, formats numbers and dates, and applies custom words without any AI model. If you enable **AI Polish**, choose an on-Mac option to keep clinical text local:

- **EG-1:** Envious Labs' free on-device model (macOS 14+, Apple Silicon) in three sizes: **EG-1** (4.7 GB download, 5.5 GB peak memory), **EG-1 Mini** (2.1 GB, 2.9 GB), and **EG-1 Micro** (805 MB, 1.6 GB), with a **Best for this Mac** badge.
- **Apple Intelligence:** Built-in, free, and local on **macOS 26 or later** with Apple Intelligence enabled in System Settings (older macOS skips to deterministic cleanup).
- **S1-mini:** A ~484 MB free on-Mac download (macOS 14+) with Tone, Structure, and Context controls.
- **Downloaded Ollama models:** Models downloaded to your Mac stay local and free. (Avoid **Ollama hosted models**, listed separately in Settings, which run on Ollama's servers and require sign-in.)

OpenAI, Gemini, and Claude are opt-in under your own API key and send transcript text directly to that provider, so avoid them unless your organization approves that route.

You can [download EnviousWispr free](/#download), grant Microphone and Accessibility permissions, and test a note in your EMR with no account or per-seat license.
