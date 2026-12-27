---
title: "AI Polish on Android"
description: "Choose where AI polish runs on Android (Off, This phone or Cloud), switch between S1-mini and EG-1 Micro, add your own cloud key, and set writing style."
category: "android"
section: "Using EnviousWispr on Android"
order: 6
keywords: ["android ai polish", "s1-mini", "eg-1 micro", "polish on this phone", "cloud polish android", "openai key android", "gemini key android", "claude key android", "tone structure context", "writing style android"]
related: ["android-phone-requirements", "android-privacy", "android-model-downloads"]
updated: 2026-12-26
deflection: "never_intervene"
---
AI polish turns raw speech recognition output into clear writing. On Android, open the **AI Polish** tab and choose where polish runs under **1 · WHERE POLISH RUNS**.

### Choose where polish runs

| Option | What happens | Internet needed |
|---|---|---|
| **Off** | No language model runs. Basic text cleanup still removes filler words and fixes spacing. | No |
| **This phone** | **S1-mini** or **EG-1 Micro** polishes your words on your phone. | No, after the download |
| **Cloud** | Your chosen cloud provider polishes your words under your own API key. | Yes |

### Polish on this phone with S1-mini or EG-1 Micro

Under **This phone**, **2 · MODEL** lets you choose between two on-device polish models:

| Model | Download and phone space | Key behavior |
|---|---|---|
| **S1-mini** | 484.2 MB download (installed during setup) | Faster on short dictations (0.8 to 1.2 s median in our 40-case phone test) and includes **Tone**, **Structure**, and **Context** controls. |
| **EG-1 Micro** | 607.4 MB download, about 1.4 GB total on this phone with its working weight cache | Our own custom-trained dictation AI model (EG-1 Community Model License). Leads in our benchmark (92.4% on our 1,462-dictation Mac cleanup test; 91% English and 69% across 10 other languages vs 87% and 59% for S1-mini in our paired test of the Android models); polishes longer dictations in parts and keeps finished parts if time runs out. See [cleanup benchmarks](/benchmarks/). |

1. **Choose a model.** Under **2 · MODEL**, tap **S1-mini** or **EG-1 Micro**.
2. **Download if needed.** If the selected model is not on your phone yet, tap **Download** (or **Download now on mobile data** if waiting for Wi-Fi). You can **Uninstall** an optional model from the same card to free storage.
3. **Adjust processing if needed.** With **S1-mini** selected, use **Processing preference** to choose **Automatic** or **Custom order** when available. On phones with less memory, you can also enable **Memory saver** under **Transcription** > **Memory and processing**.

If an on-device polish model is unavailable or times out, your words fall back to basic cleanup rather than failing. See [Android phone requirements](/help/android-phone-requirements/) for supported device details.

### Set S1-mini's writing style

When **S1-mini** is selected, three settings under **WRITING STYLE** shape its output. Each change applies to your next dictation.

| Setting | Options | What it changes |
|---|---|---|
| **Tone** | **Casual**, **Semi-casual**, **Semi-formal**, **Formal** | **Semi-formal** and **Formal** keep standard capitals and full stops. **Casual** and **Semi-casual** write the way you would text. |
| **Structure** | **Prose**, **Lists** | **Lists** turns a spoken run of items into bullet points. **Prose** keeps everything as sentences. |
| **Context** | **General**, **Email** | **Email** asks **S1-mini** to format dictated greetings and sign-offs as an email. Check the result before sending, as AI can change wording or make a mistake. |

### Polish in the cloud with your own key

1. **Pick a provider.** Tap **Cloud**, then select **OpenAI**, **Gemini**, or **Claude**.
2. **Add and verify your key.** Paste your API key and tap **Check**. The screen links to the provider page where you can create a key. EnviousWispr encrypts your API key using Android Keystore and never writes it to logs.
3. **Pick a model.** Under **4 · MODEL**, choose a model from the list.

With **Cloud** selected, your dictated text and up to 50 saved custom words, along with any aliases for those words, go directly to that provider under your key. If you still use a self-hosted server configured in an earlier version, the same text and spelling hints go directly to that server. Your audio stays on your phone. The provider's charges and terms apply.

### How you know it worked

The status badge at the top of the **AI Polish** tab updates to show your active mode and model, and your next dictation uses that configuration.
