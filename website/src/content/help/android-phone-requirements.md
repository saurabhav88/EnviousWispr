---
title: "Which Android Phones Are Supported"
description: "EnviousWispr for Android needs Android 13 or newer, a 64-bit phone and at least 6 GB of memory. Here is what works best, what is not supported, and how much storage models use."
category: "android"
section: "Getting Started on Android"
order: 7
keywords: ["android requirements", "supported phones", "android 13", "6 gb memory", "will it run on my phone", "phone not supported", "galaxy", "pixel", "android go", "storage needed android", "eg-1 micro storage", "cohere small storage"]
related: ["android-setup", "android-ai-polish", "android-model-downloads"]
updated: 2026-12-25
deflection: "never_intervene"
---
EnviousWispr for Android requires Android 13 or newer, a 64-bit ARM phone with at least 6 GB of memory, and about 1.2 GB of free storage for its two default on-device models.

### What works best

EnviousWispr works best on recent flagship phones such as the Galaxy S26 Ultra and Pixel 8. Many mid-range phones work as well, with dictation and on-device AI polish taking a few seconds longer. On those phones, setup displays **Dictation and on-device AI polish may be slow on this phone.**

### What is not supported

Entry-level phones with older processors and Android Go devices are not supported, and Google Play does not offer the app to most of them.

If EnviousWispr is installed on an unsupported device, it displays **This phone isn't supported**, and dictation and model downloads are turned off on that phone.

### Storage requirements

Initial setup downloads two models totaling about 1.2 GB. Additional models you can download in Settings require extra space:

| Model or feature | Storage used on phone | When downloaded |
|---|---|---|
| **Parakeet Ultra** (default speech) | 667.8 MB | Setup |
| **S1-mini** (default on-phone polish) | 484.2 MB | Setup |
| **Cohere Small** (additional speech) | 488.5 MB | **Transcription** tab |
| **EG-1 Micro** (Envious Labs on-phone polish) | 607.4 MB download plus ~840.5 MB working cache (~1.4 GB total) | **AI Polish** tab |
| **Self-Learning Dictionary** (when enabled) | ~315.9 MB base plus ~88.9 MB for **S1-mini** (~404.8 MB total), or ~45.6 MB plus ~700.0 MB working cache (~1.1 GB total) for **EG-1 Micro** | **Dictionary** settings |

Wi-Fi is recommended for setup and additional model downloads. Open **Storage** from the navigation drawer to see the exact space used on your phone. See [Model Downloads and Updates on Android](/help/android-model-downloads/), [AI Polish on Android](/help/android-ai-polish/), [cleanup benchmarks](/benchmarks/), and [Privacy on Android](/help/android-privacy/).
