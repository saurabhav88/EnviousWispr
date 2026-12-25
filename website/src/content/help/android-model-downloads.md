---
title: "Model Downloads and Updates on Android"
description: "How EnviousWispr downloads its speech, polish, and dictionary-learning models on Android, why it waits for Wi-Fi, and how model updates work."
category: "android"
section: "Using EnviousWispr on Android"
order: 8
keywords: ["waiting for wi-fi", "model download android", "use mobile data", "download stuck", "new speech model available", "new polish model available", "model update android", "a model is updating", "download failed android", "cohere small", "eg-1 micro", "self-learning dictionary"]
related: ["android-setup", "android-phone-requirements", "android-ai-polish"]
updated: 2026-12-25
deflection: "never_intervene"
---
EnviousWispr downloads its default speech and AI polish models during setup so dictation runs offline. You can also download additional speech, AI polish, and dictionary-learning models from Settings, or manage downloads under **Storage**. See [Privacy on Android](/help/android-privacy/) for how on-device models and downloads handle your data.

### Available on-device models

| Model | Purpose | Size on phone | Where to get or remove it |
|---|---|---|---|
| **Parakeet Ultra** | Speech recognition (25 European languages) | 667.8 MB | Installed during setup; managed on **Transcription** |
| **Cohere Small** | Speech recognition (14 languages) | 488.5 MB | **Transcription** tab (**Get & use**) |
| **S1-mini** | On-phone AI polish with **Tone**, **Structure**, and **Context** | 484.2 MB | Installed during setup; managed on **AI Polish** |
| **EG-1 Micro** | Envious Labs on-device AI polish model (EG-1 Community Model License; see [cleanup benchmarks](/benchmarks/)) | 607.4 MB download + ~840.5 MB weight cache (~1.4 GB total) | **AI Polish** tab under **This phone** > **2 · MODEL** |
| **Learn from my edits** | **Self-Learning Dictionary** edit detector and checker | ~315.9 MB base + ~88.9 MB (**S1-mini**) or ~45.6 MB + ~700.0 MB cache (**EG-1 Micro**) | **Dictionary** tab gear icon (**Dictionary settings**) |

When you tap **Get & use** beside **Cohere Small** on **Transcription**, your current speech engine keeps dictating until **Cohere Small** finishes downloading and switches in automatically.

### Why a download says Waiting for Wi-Fi

Model downloads wait for Wi-Fi by default so large files do not use your mobile data plan without permission. Downloads also pause while your phone is low on storage.

**Allow mobile data downloads.** During setup, tap **Use mobile data**. To change this setting at any time, open the navigation drawer, tap **Storage**, and turn on **Download models on mobile data** under **Downloads**.

### Pause, resume, retry, or check storage

While a speech model downloads, a notification shows **Downloading** with **Pause** and **Cancel**, and its card on **Transcription** offers **Pause**, **Resume**, **Retry**, or **Download now on mobile data**. While a polish model downloads, the notification shows **Cancel**, and its card under **AI Polish** offers **Cancel download**, **Resume**, **Retry download**, or **Download now on mobile data**. Paused download notifications show **Resume** and **Cancel**. A model shows **Ready** once its files are downloaded and verified.

To inspect how much space each model and its working cache use, open the navigation drawer and tap **Storage**. You can remove an additional speech model on **Transcription**, tap **Uninstall** for a downloaded polish model on **AI Polish**, or turn off **Self-Learning Dictionary** and tap **Remove files** under **Dictionary settings**.

### When a model update arrives

If downloads are set to Wi-Fi only, a model update is waiting, and you open EnviousWispr off Wi-Fi, the app asks **New speech model available** or **New polish model available** with the download size. If you dismiss the prompt without choosing, it asks again next time.

| Choice | What happens |
|---|---|
| **Download now** | Downloads this update over mobile data without changing your Wi-Fi-only setting. |
| **Wait for Wi-Fi** | Keeps the update queued until your phone connects to Wi-Fi. |

While an update downloads, dictation keeps using your current verified model. During the brief moment files are swapped, starting a dictation may show **A model is updating. Try again in a moment.**
