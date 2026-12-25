---
title: "System Requirements"
description: "EnviousWispr for Mac needs Apple Silicon and macOS 14 or later, plus some disk space for its models."
category: "getting-started"
section: "Basics"
order: 2
keywords: ["requirements", "supported macs", "will it run", "intel", "apple silicon", "m1", "m2", "m3", "m4", "macos version", "sonoma", "sequoia", "compatible", "does it work on my mac", "old mac", "disk space", "how much space", "download size", "storage", "8 GB", "memory"]
updated: 2026-12-25
deflection: "can_resolve"
---
EnviousWispr is a free dictation app for macOS. It runs on any Mac with Apple Silicon (M1 or later) running macOS 14 Sonoma or later. Intel Macs are not supported. The separate [Android app](/android/) needs Android 13 or later on a 64-bit phone with at least 6 GB of memory.

### Will EnviousWispr run on my Mac?

You need three things:

- **A Mac with Apple Silicon.** That means an M1, M2, M3, M4, or newer chip. Open the Apple menu and choose **About This Mac**. If the **Chip** line starts with Apple, your Mac meets this requirement.
- **macOS 14 Sonoma or later.** The same **About This Mac** window shows your macOS version.
- **A microphone.** The built-in microphone on your Mac works well, and you can also use external microphones, AirPods, and Bluetooth headsets.

### How much disk space does EnviousWispr need?

The application file is small. During setup it downloads the speech model you choose, and Setup recommends one for your language and your Mac.

| Speech model | Download size | Languages | Notes |
|---|---|---|---|
| **Cohere Small** | 386 MB | 14 | Suggested during setup on M1-family Macs or Macs with under 16 GB of memory |
| **Parakeet Ultra** | 632 MB | 25 European | Fast on-device transcription |
| **Whisper** | 886 MB | 99+ | Broadest language support |
| **Cohere Large** | 1.4 GB | 14 | Marked **Slower on this Mac** on M1-family or under-16 GB Macs, still selectable |

You can add or remove speech models later under **Dictation Settings** > **Engine**. See [Model Downloads and Management](/help/model-downloads-and-management/).

After setup, EnviousWispr can download two more small models for the [Self-Learning Dictionary](/help/self-learning-dictionary/):

- **A model that spots your corrections**, about 320 MB. EnviousWispr normally downloads it once first-run setup and your speech model have finished.
- **Envious Word Check**, about 500 MB. EnviousWispr downloads it only while **Enable Dictionary** and **Fix words it learned** are on and a polish choice you use has no word check of its own. That applies to Apple Intelligence, a cloud provider, Ollama, or no polish, for dictation or for **Transcribe a File**. EG-1 and S1-mini bring their own word checks.

Downloaded AI polish models use extra disk space. To free up space by removing models you no longer need, see [Model Downloads and Management](/help/model-downloads-and-management/).

### What does AI polish need?

AI polish removes filler words, fixes grammar and punctuation, and formats dictation on your Mac or with a provider you choose. On a new install, Setup recommends **EG-1** (available in **EG-1**, **EG-1 Mini**, and **EG-1 Micro** sizes), EnviousWispr's own free on-device cleanup models under the EG-1 Community Model License. If you turn **Enable AI Polish** off, these requirements do not apply.

| AI polish option | Where it runs | Download / space needed | OS, memory, and account requirements |
|---|---|---|---|
| **Apple Intelligence** | On your Mac | Built into macOS | macOS 26 or later on a Mac model that supports Apple Intelligence |
| **EG-1** | On your Mac | 4.7 GB (~10.4 GB free while installing) | macOS 14 or later, Apple Silicon |
| **EG-1 Mini** | On your Mac | 2.1 GB (~4.6 GB free while installing) | macOS 14 or later, Apple Silicon |
| **EG-1 Micro** | On your Mac | 805 MB (~1.8 GB free while installing) | macOS 14 or later, Apple Silicon (**Best for this Mac** at 8 GB in English) |
| **S1-mini** | On your Mac | 484 MB (~1 GB free while installing) | macOS 14 or later, Apple Silicon (smallest built-in download; best in English) |
| **Ollama (local)** | On your Mac | Depends on the model you pull | Ollama installed and enough free memory for your chosen model |
| **Ollama (hosted)** | Ollama servers | No local model download | Ollama installed, Ollama account sign-in, and an internet connection |
| **OpenAI** | Cloud | None | Internet connection plus a ChatGPT Plus or Pro plan or your own OpenAI API key |
| **Gemini or Claude** | Cloud | None | Internet connection plus your own API key from that provider |

For **EG-1**, the **AI Polish** page marks the size that suits your Mac's memory as **Best for this Mac**. On a Mac with 8 GB of memory that is **EG-1 Micro**, or **EG-1 Mini** if you set a fixed language other than English.

### What do EnviousMeet meeting summaries need?

- **EG-M**, our dedicated model for EnviousMeet meeting summaries, is a one-time ~6.5 GB download and runs on Apple Silicon Macs running macOS 14 or later with at least 16 GB of memory.
- **Apple Intelligence**, **Ollama**, and **OpenAI, Gemini, or Claude** follow the same macOS, memory, internet, and account requirements listed above. Meeting summaries with Ollama also need **Ollama 0.12.6 or later**.
