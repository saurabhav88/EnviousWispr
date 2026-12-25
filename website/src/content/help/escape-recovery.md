---
title: "Escape Recovery"
description: "Get back a recording you cancelled by mistake: Escape Recovery keeps it for 24 hours instead of throwing it away."
category: "recording-and-keybinds"
section: "Recording"
order: 6
keywords: ["escape recovery", "cancelled by mistake", "i cancelled by accident", "get my dictation back", "undo cancel", "recover a cancelled recording", "keep a cancelled recording", "pressed escape by mistake", "lost what i said", "accidental cancel", "dictation cancelled", "undo button", "deleted in 23h", "cancelled recording disappeared"]
related: ["canceling-a-recording", "transcript-history"]
updated: 2026-12-25
deflection: "can_resolve"
---
**Escape Recovery** keeps a recording when you cancel it with your cancel keybind instead of discarding it immediately. It is on by default. If Escape Recovery saves a transcript, use **Undo** or find it in **History** for 24 hours. Recordings cancelled during startup, takes that are too short, or takes with no detectable speech can still end without a recoverable transcript.

### I cancelled by mistake. How do I get my dictation back?

When Escape Recovery saves a transcript after processing, a **Dictation cancelled** notice with an **Undo** button appears, and the text also waits in **History** for 24 hours.

1. **Click Undo on the notice.** EnviousWispr tries to paste your text back into the box you were dictating into.
2. **Paste manually if it copies instead.** If EnviousWispr cannot reach that box, it leaves the text on your clipboard and shows **Copied. Press ⌘V to paste**. **Undo** cannot switch back to a browser tab you navigated away from, so return to that tab, click the text box you want and press ⌘V.
3. **Recover later from History.** If you miss the notice, open **History**, click **···** on the entry's card, and choose **Paste** to deliver the text to the app you were using before you opened EnviousWispr.

### What happens when I cancel a recording

Your cancel keybind (Escape by default) still stops recording immediately without pasting. When the take already captured enough audio with speech to process, EnviousWispr transcribes and polishes it the way it would any dictation, then holds the result instead of pasting it:

- **A new recording waits until processing finishes:** As with any dictation, you cannot start a new recording until transcription and polish complete. Recordings cancelled during startup, takes that are too short, and takes with no speech end without a recoverable transcript.
- **AI polish runs as usual:** If you use a cloud provider, polish runs under your own account (such as your API key, ChatGPT plan or Ollama sign-in) and counts toward your usage as usual. **Faster polish** is not used, even if it is enabled.

In **Push to Talk**, pressing your recording keybind three times within half a second when starting a recording also acts as a cancel. **Escape Recovery** treats that triple-press the same as your cancel keybind and keeps the recording too.

### Turn Escape Recovery on or off

1. **Open EnviousWispr.** Click the EnviousWispr icon in your menu bar and choose **Open EnviousWispr**.
2. **Open Keybinds.** Click **Keybinds** in the sidebar.
3. **Toggle Escape Recovery.** Locate **Escape Recovery** below **Cancel recording** and switch it on or off.

The switch updates immediately. With **Escape Recovery** off, your cancel keybind discards the recording the moment you press it.

Each recording follows the setting as it stood when that recording started: changing the switch applies from your next recording, never to one already running. Any cancelled dictation already in **History** remains there until its 24-hour countdown ends or you click **Keep**.

### Throw a recording away for good

The floating recording bar has no Cancel button, and the main window toolbar only offers **Stop**. To discard a recording without keeping it in History:

- **Before recording:** Switch off **Escape Recovery** under **Keybinds** so every cancel keybind press discards immediately.
- **While transcribing:** Press your cancel keybind a second time before AI polish starts (see below).
- **After it reaches History:** Open the card's **···** menu in **History** and choose **Delete dictation**.

### Change my mind while it is still working

Press your cancel keybind a second time **while the recording is still being transcribed** and the result is discarded when transcription finishes. Once the text moves on to AI polish, pressing your cancel keybind again no longer discards it, and the dictation is kept in **History** for 24 hours (where you can delete it manually).

Pressing your cancel keybind again never makes transcription finish sooner, so you still have to wait until processing finishes before starting a new recording. A third press does nothing.

### How long a cancelled recording is kept

A kept dictation appears in **History** with a countdown badge such as **Deleted in 23h**. It remains available for 24 hours, after which EnviousWispr removes it automatically while running or at the next app launch if the 24 hours expired while EnviousWispr was closed.

| History action | Effect on the cancelled dictation |
| :--- | :--- |
| **Keep** | Saves the dictation permanently and stops the 24-hour countdown. The badge changes to **Kept**, and the entry enters search and dictation counts. |
| **Paste** (under **···**) | Pastes the text into the app you were using before opening EnviousWispr, which may differ from where you started dictating. |

Cancelled dictations are excluded from **History** search and your dictation counts until you click **Keep**.

### Where the audio and text go

EnviousWispr saves only the resulting text in **History** and deletes the audio once the text is saved. Audio never leaves your Mac. If you use a cloud provider for AI polish, the text goes directly to that provider under your own account as usual, and Envious Labs receives neither the audio nor the text.
