---
title: "Start a Dictation on Android"
description: "Start and stop dictation from the floating bubble, side button double-press, Quick Settings tile, or app microphone button, and configure Transcription controls on Android."
category: "android"
section: "Using EnviousWispr on Android"
order: 3
keywords: ["android bubble", "floating bubble", "tap to dictate", "hold to talk android", "recording pill", "quick settings tile", "side button", "move the bubble", "hide the bubble", "bubble look", "smoke clear bare", "memory saver", "cohere small", "casual mode"]
related: ["android-bubble-not-showing", "android-text-did-not-land", "android-ai-polish"]
updated: 2026-12-25
deflection: "never_intervene"
---
You can start a dictation on Android from the floating bubble beside Gboard, Samsung Keyboard, or whichever keyboard you already use, by pressing your phone's side button twice, from the Quick Settings tile, or from the microphone button inside EnviousWispr.

### Tap or hold the bubble

When [Accessibility access](/help/android-accessibility-access/) is on, the floating bubble appears above your keyboard on the right edge whenever a compatible text box is active, unless you dragged it to another spot. See [Privacy on Android](/help/android-privacy/) for what stays on your phone and what is reported.

| How you start | How you finish | Best for |
|---|---|---|
| **Tap** the bubble | Tap the **check** | Longer thoughts, hands free while you speak |
| **Hold** the bubble | Let go | Short messages |

When you tap, the bubble expands into a recording pill with a timer, a sound meter, an **X** to cancel, and a **check** to finish. When you hold, the pill shows a recording indicator and the sound meter until you let go. A recording stops at 10 minutes, with a warning when less than 1 minute remains.

If you allowed notifications, a persistent notification shows **EnviousWispr is listening** with **Stop** and **Cancel** buttons while recording runs.

### Move, hide, or restyle the bubble

- **Move it.** Drag the bubble anywhere along the side of the screen. It snaps to the nearer edge and stays there; dragging does not start a recording.
- **Hide it for now.** Drag the bubble onto **Drop to hide**. It stays hidden until the next text box you open.
- **Hide it in specific apps.** Open the navigation drawer, tap **Appearance**, and use **Where it appears** to toggle **Show on password boxes** or tap **Hide in an app** (with **Show again** to bring it back).
- **Change its look.** Open **Appearance** > **Floating button** and pick **Smoke**, **Clear**, or **Bare**.

### Other ways to start

| Method | How to use it | Where finished words go |
|---|---|---|
| **Side button double-press** | On phones set to launch the assistant on a side-button double-press, press the side button twice and speak. | Into the active text box when Accessibility access is on, or to the clipboard / **History** outside a text box |
| **Quick Settings tile** | Add the **EnviousWispr** tile to your Quick Settings panel, tap it to start, and tap again to stop. | Clipboard if **Auto-copy to clipboard** is on, otherwise **History** |
| **In-app microphone button** | Open EnviousWispr and tap the microphone button at the top of the screen. | Clipboard if **Auto-copy to clipboard** is on, otherwise **History** |

### Transcription and recording controls

Open the **Transcription** tab to choose your speech model and cleanup rules:

- **Speech engine.** Switch between **Parakeet Ultra** (25 European languages) and **Cohere Small** (488.5 MB download, 14 languages including Arabic, Chinese, Japanese, Korean, and Vietnamese). Tap **Compare languages** to see the full list.
- **Recording.** Turn **Stop on silence** on or off, and adjust **Stop after** from 0.5s to 3.0s to control how long a pause ends recording automatically.
- **Text cleanup.** Toggle **Remove filler words** (`uh, hmm`), **Spoken emoji** (`"thumbs up emoji"` to 👍), **Spoken punctuation** (`"new paragraph"` to ¶; `"slash remind"` is always on), **Casual mode** (no final full stop), and **English preference** (**American** or **British**).
- **Memory and processing.** Tap **Memory and processing** at the bottom of **Transcription** to toggle **Memory saver** (loads AI Polish after transcription; can be slower) or set **Unload speech model** (from **Immediately** up to **60 minutes**, or **Never**). Note that speech processing shows **Runs on CPU**, and on-device AI Polish still unloads the speech model while **Memory saver** is on.

### How you know it worked

Your finished words appear at the cursor after the recording pill closes, or a brief message tells you whether they were copied to the clipboard or saved in **History**. If your words did not land in the text box, see [Text Did Not Appear on Android](/help/android-text-did-not-land/).
