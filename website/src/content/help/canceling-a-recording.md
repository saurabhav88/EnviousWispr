---
title: "Canceling a Recording"
description: "Stop a recording without pasting anything, and choose whether to keep what you said."
category: "recording-and-keybinds"
section: "Recording"
order: 5
keywords: ["cancel", "stop without pasting", "throw away", "discard", "escape", "abort", "undo", "didnt mean to record", "delete recording", "cancel recording", "started recording by accident", "cancel button", "triple press"]
related: ["recording-won-t-stop-or-seems-stuck", "escape-recovery"]
updated: 2026-12-25
deflection: "can_resolve"
---
To stop a recording without pasting anything, press your cancel keybind (Escape by default). By default, **Escape Recovery** keeps what you said in **History** for 24 hours if a transcript is saved, in case you cancelled by mistake.

Recordings cancelled during startup, takes that are too short, or takes with no detectable speech can still end without a recoverable transcript. To discard cancelled recordings immediately instead, switch off **Escape Recovery** under **Keybinds**, or press your cancel keybind a second time while transcription is still running.

### Cancel a recording I started by accident

Press your cancel keybind (Escape by default) while recording is active. The recording bar disappears, nothing is pasted into your app, and your cursor stays untouched.

How you cancel depends on your current recording mode:

| Mode | How to cancel without pasting | What stops and pastes instead |
| :--- | :--- | :--- |
| **Push to Talk** | Press your cancel keybind (Escape by default), or press your recording keybind three times within half a second when starting. | Releasing your recording keybind stops and pastes. |
| **Toggle** | Press your cancel keybind (Escape by default) while recording. | Pressing your recording keybind again stops and pastes. |
| **Hands-free** (locked in Push to Talk) | Press your cancel keybind (Escape by default) while recording, or press your recording keybind a third time within half a second of starting a double-press. | After half a second has passed since locking, pressing your recording keybind once stops and pastes. |

### Get back a recording I cancelled

By default, your cancel keybind (Escape by default) uses **Escape Recovery** instead of discarding immediately. When the take has enough audio with speech to process, EnviousWispr finishes transcribing and polishing it. Only a successful **Escape Recovery** save creates the **Dictation cancelled** notice with an **Undo** button, and when saved, you can also find the transcript in **History** for 24 hours.

This behavior is controlled by **Escape Recovery**, which is on by default. [Escape Recovery](/help/escape-recovery/) explains recovery, retention and cloud polish usage in full.

Because the recording is kept and processed, a new recording cannot start until the cancelled one finishes processing, the same as after any dictation. If you use a cloud provider for AI polish, polish runs under your own account and counts toward your usage as with any normal dictation.

### Throw a recording away for good

The floating recording bar has no Cancel button, and the main window toolbar only shows **Stop**. Depending on your setup, you can discard a recording permanently in several ways:

- **Switch off Escape Recovery:** With **Escape Recovery** off in **Keybinds**, pressing your cancel keybind drops the recording immediately without transcribing, pasting or saving to History.
- **Press your cancel keybind again while transcribing:** If **Escape Recovery** is on, pressing your cancel keybind (Escape by default) a second time while the recording is still being transcribed discards the result as soon as transcription finishes (before AI polish begins).
- **Press another ordinary key (bare-modifier Push to Talk only):** During the first second of a recording started with a single modifier key, pressing another ordinary key outside configured shortcuts and Space dismisses and discards the take at once.
- **Delete from History:** If a cancelled dictation already reached **History**, click **···** on its card and choose **Delete dictation**.

### Make your cancel keybind discard the recording too

1. **Open EnviousWispr.** Click the EnviousWispr icon in your menu bar and choose **Open EnviousWispr**.
2. **Open Keybinds.** Click **Keybinds** in the sidebar.
3. **Switch off Escape Recovery.** Turn off the **Escape Recovery** switch below **Cancel recording**.

The switch turns off immediately and applies starting with your next recording. After that, pressing your cancel keybind (Escape by default) discards the recording at once without transcribing or saving it.

### Change the cancel key

1. **Open EnviousWispr.** Click the EnviousWispr icon in your menu bar and choose **Open EnviousWispr**.
2. **Open Keybinds.** Click **Keybinds** in the sidebar.
3. **Set a new key.** Click the keys field (labeled **Change**) in the **Cancel recording** row and press the key you want to use.

The new key saves immediately and appears in the field. Pressing that key during your next recording cancels it.
