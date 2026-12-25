---
title: "On-Device Mac Dictation for Healthcare Charting"
description: "How clinicians use local Mac dictation for SOAP notes, referrals, and discharge summaries while keeping patient audio on their Mac."
topic: privacy-offline
pubDate: 2026-04-30
updatedDate: 2026-12-25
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
    answer: "No. EnviousWispr is a free local dictation app, not a compliance certification or an EMR. Your clinic still manages its EMR, BAA obligations, access controls, screen lock, and local History."
  - question: "Does patient audio ever leave my Mac?"
    answer: "No. All four speech models run on Apple Silicon on your Mac. By default, Save new dictation audio keeps playback clips locally in History under App Settings > Recordings until you delete them or change your keep period."
  - question: "Which AI Polish options keep clinical text on my Mac?"
    answer: "EG-1 in all three sizes, Apple Intelligence on macOS 26 or later when turned on, S1-mini, and Ollama models you download to your Mac all process text locally. You can also turn Enable AI Polish off for local cleanup and custom words alone."
  - question: "Can EnviousWispr learn specialized drug names and clinical terms?"
    answer: "Yes. You can turn on the Medical vocabulary pack, add terms in Dictionary > Your Words, highlight a word and press Control Shift W for Quick Add, or fix a misheard spelling inside a supported field so Self-Learning Dictionary learns it locally."
---

Finishing clinic at 5:30 p.m. instead of typing SOAP notes at 9:00 p.m. comes down to getting assessment narratives into your EMR right after you step out of the exam room. Legacy medical suites often carry per-clinician annual fees, while cloud dictation apps upload patient names and exam-room audio to third-party servers. Built-in Apple Dictation also lacks custom clinical dictionaries and reusable note templates.

EnviousWispr keeps speech recognition on your Apple Silicon Mac (M1 or later, macOS 14 Sonoma or newer) and ships free under GPLv3, with no account or per-seat license. You click into an EMR field, hold a keybind, speak your note, and release. If you want to compare categories across cost and architecture, see [compare dictation tools](/compare/).

## Where the privacy boundary sits

All four speech models run on your Mac: Parakeet Ultra (25 European languages), Cohere Large (14 languages), Cohere Small (14 languages), and Whisper (99+ languages). Once your chosen models finish downloading, dictation works offline in basement exam rooms, rural clinics, and restricted hospital networks. On a modern Apple Silicon Mac with AI Polish off, short notes transcribe in a fraction of a second (Parakeet Ultra measured 0.2 s after 30 s of speech on an M6 Mac mini with 16 GB; older Macs take longer).

Here is what stays local and what your clinic still owns:

- **Patient audio stays on your Mac:** While you record, a temporary encrypted backup protects audio on your Mac and is marked for deletion once text saves. Separately, **Save new dictation audio** is on by default under **App Settings > Recordings > Keep audio > Dictations** (default keep period: **Until I delete them**, changeable to **1 day**, **7 days**, or **30 days**) so playback clips stay in **History** until deleted or expired ([History](/help/transcript-history/)).
- **Clinical text depends on your polish choice:** Text stays on your Mac when **Enable AI Polish** is off or when you pick an on-Mac model (**EG-1**, **Apple Intelligence** on macOS 26+ when turned on, **S1-mini**, or a downloaded **Ollama** model).
- **No HIPAA or BAA claim:** EnviousWispr is a local dictation app, not HIPAA certification, SOC 2 attestation, an EMR, or a BAA-covered vendor. Your clinic manages its EMR, BAA obligations ([HHS cloud computing guidance](https://www.hhs.gov/hipaa/for-professionals/special-topics/health-information-technology/cloud-computing/index.html)), access controls, screen lock, exam-room privacy, and clearing **History**.
- **Diagnostics and clipboard managers:** Under **App Settings > Privacy**, **Share usage metrics** (stops immediately) and **Send crash reports** (applies on restart) carry no audio or dictated words; for the two non-dictation text exceptions (filtered failed Settings searches and **Send Feedback** help checks to TypeSafe), see [What Data Is Collected](/help/what-data-is-collected/) and [Privacy Overview](/help/privacy-overview/). Under **Dictation Settings > Clipboard**, **Hide dictations from clipboard manager apps** starts off, so third-party clipboard tools like Raycast, Maccy, or Paste can keep pasted text unless you enable it, and missed-paste fallbacks remain unmarked ([Clipboard Preservation](/help/clipboard-preservation/)).

## Charting notes, referrals, and discharge summaries

With Accessibility permission allowed, EnviousWispr aims for the text box where your cursor sat when you started speaking, whether in a web EMR or a Mac client, and restores your previous clipboard afterward in local apps ([How Text Gets Pasted](/help/how-text-gets-pasted-into-your-app/)).

When Dr. Elena Vasquez finishes an outpatient follow-up, she clicks into the assessment field, holds Right Option, and dictates the visit before moving to the next room. After local cleanup removes filler words and formats numbers, the chart entry lands ready for review:

> "58-year-old female with two weeks of exertional dyspnea, denies chest pain or fever. Exam shows bilateral lower extremity edema and a new S3 gallop. EKG shows new left bundle branch block; BNP is 1,400. Likely new heart failure with reduced ejection fraction. Starting guideline-directed therapy and referring to cardiology for echocardiogram. Follow up in two weeks."

For referral letters or longer discharge summaries, double-press your keybind or press **Space** while holding a single-modifier keybind to lock hands-free mode, or switch to **Toggle** mode under **Keybinds** (one take runs up to one hour, with a one-minute warning before stopping).

## Teaching it drug names and clinic terms

EnviousWispr doesn't ship specialty-tuned medical acoustic models like legacy medical suites, so rare drug names and clinic acronyms benefit from a minute of setup:

1. **Vocabulary Packs:** Turn on **Medical** and **Names** under **Dictionary > Vocabulary Packs**.
2. **Your Words and Quick Add:** Add clinic drugs or shorthand in **Dictionary > Your Words**, or highlight a term in an app that exposes selections and press **Control Shift W** for **Quick Add**.
3. **Self-Learning Dictionary:** Fix a misheard word inside a supported field and EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) can learn both the spelling and mishearing locally on your Mac.

Under **Snippets**, save normal-exam blocks (such as `backslash normal exam`), patient instructions, or referral closings behind `backslash` plus a trigger. Live fill-ins like `{{date}}`, `{{time}}`, and `{{clipboard}}` fill automatically, and AI Polish leaves saved snippet text untouched ([Using Snippets](/help/using-snippets/)).

## Choosing an AI Polish option for clinical notes

Turn **Enable AI Polish** off to rely purely on local filler cleanup, formatting, and your dictionary, or pick an option under **AI Polish** that fits your clinic's policy:

| Option | Where clinical text goes | Notes for clinics |
|---|---|---|
| **AI Polish off** | Stays on your Mac | Local filler removal, numbers/dates, and custom words only |
| **EG-1** | Stays on your Mac | Free download in three sizes for macOS 14+ (4.7 GB, 2.1 GB, or 805 MB) |
| **Apple Intelligence** | Stays on your Mac | Free and built into macOS 26+ when turned on; older macOS skips to local basic cleanup |
| **S1-mini** | Stays on your Mac | Free ~484 MB download for macOS 14+ with Tone, Structure, and Context controls |
| **Ollama (downloaded)** | Stays on your Mac | Free local models pulled to your Mac |
| **Ollama (hosted)** | Ollama's servers | Listed under **Runs on Ollama's servers**; requires Ollama sign-in and may need a paid plan |
| **OpenAI, Gemini, or Claude** | Provider's servers | Opt-in; OpenAI works with a ChatGPT Plus or Pro plan ([guide](/help/using-your-chatgpt-plan-for-ai-polish/)) or API key, and Gemini and Claude use your API key |

Cloud polish requests send clinical text straight to that provider along with custom words, destination app name, and chosen language ([AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/)). Only turn on a cloud option if your clinic explicitly approves and covers that provider.

Click the menu bar icon and choose **Open EnviousWispr** whenever you want to adjust models, or [download EnviousWispr free](/#download) (Apple Silicon, macOS 14+, Microphone and Accessibility permissions) and clear your charts before heading home.
