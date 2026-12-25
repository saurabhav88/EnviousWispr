---
title: "Hands-Free Mode (Long Dictation)"
description: "Lock recording on with a double press, or by pressing Space while you hold the key, so you can keep talking without holding it."
category: "recording-and-keybinds"
section: "Recording"
order: 2
keywords: ["hands free", "handsfree", "long dictation", "dont want to hold", "dont want to hold the key", "hold the key", "without holding", "let go", "keep recording", "long recording", "stop holding the key", "double press", "lock recording", "double tap", "record without holding", "press space", "space while holding", "lock while holding", "already holding the key", "switch to hands free"]
related: ["voice-activity-detection-and-auto-stop", "recording-won-t-stop-or-seems-stuck"]
updated: 2026-12-25
deflection: "can_resolve"
---
Hands-free mode locks recording on so you do not have to hold the key while you talk. It suits anything longer than a sentence or two, such as a blog post, a long email or meeting notes, and works whenever **Recording mode** is set to **Push to Talk**.

### Ways to enter hands-free mode

| Method | Best for | Keybind requirement |
| :--- | :--- | :--- |
| **Double-press** | Locking hands-free from the start of a recording. | Works with any recording keybind in **Push to Talk**. |
| **Hold + Space** | Switching to hands-free while you are already holding the key. | Requires a bare modifier keybind (such as Right Option) in **Push to Talk**. |

### How to record without holding the key

To start in hands-free mode right away, double-press your recording keybind:

1. **Press and release.** Press your recording keybind once and let go.
2. **Press again within half a second.** Press the keybind a second time within half a second of the first press.

The floating recording bar updates to show that hands-free mode is active. If it does not update, the second press came after the half-second window and the recording ends normally; try the double-press slightly faster.

### Lock a recording you are already holding

If you are already holding your recording keybind and want to let go without losing the recording, keep holding it and press **Space**. The recording bar updates to show that recording is locked on, and you can release your keybind. EnviousWispr intercepts that **Space** press to lock recording, so no space is typed into your app.

- **Works at any point:** You can press **Space** at any moment while holding your keybind, including during the first second.
- **Requires a bare modifier keybind in Push to Talk:** Hold only your recording modifier key (such as Right Option, the default) with Caps Lock off; holding an extra modifier such as Shift prevents locking, though left and right keys of the same modifier count as one.
- **When it does not apply:** Key combinations, **Toggle** mode, and macOS Secure Input (enabled by some password fields) prevent **Space** from locking recording.
- **macOS shortcut overlap:** Some macOS shortcuts also pair **Space** with a modifier, such as Command+Space for Spotlight. If macOS reacts when you press **Space**, choose another recording keybind or adjust the macOS shortcut under **System Settings** > **Keyboard** > **Keyboard Shortcuts**.
- **Verify the lock before releasing:** If the recording bar does not show that recording is locked on, do not rely on releasing the key to keep recording. Click **Stop** in the main EnviousWispr window toolbar (or choose **Stop Recording** in the menu bar menu) to finish and paste, or press your cancel keybind (Escape by default) to stop without pasting.

In **Toggle** mode you do not need hands-free locking, because one press starts recording and a second press stops it. See [Toggle Mode](/help/toggle-mode/).

### Stop a hands-free recording

Once hands-free recording is locked on, use any of these actions to finish or cancel:

- **Press your recording keybind once:** After half a second has passed since locking, press your recording keybind once to stop and deliver your text to the app you started in.
- **Press your cancel keybind (Escape by default):** Recording stops without pasting anything. By default, [Escape Recovery](/help/escape-recovery/) is on: if it saves a transcript, use **Undo** or find it in **History** for 24 hours.
- **Discard without saving in History:** To have your cancel keybind discard immediately instead of keeping the recording in History, switch off **Escape Recovery** under **Keybinds**, or press your cancel keybind a second time while transcription is still running. You can also delete any kept entry from **History**.

A third quick press within half a second of your first press cancels a recording you started with a double-press. Otherwise, presses within half a second of locking are ignored so a key bounce does not end your recording early.

### How long can a hands-free recording be?

A single recording can last up to one hour (60 minutes). EnviousWispr warns you one minute before the limit, then stops automatically when the hour is up and transcribes everything you said.

### Stop recording when I stop talking

You can have EnviousWispr stop a recording automatically after a pause in your speech instead of pressing the keybind to finish. The [auto-stop guide](/help/voice-activity-detection-and-auto-stop/) covers every option.

1. **Open EnviousWispr.** Click the EnviousWispr icon in your menu bar and choose **Open EnviousWispr**.
2. **Open Engine settings.** Click **Dictation Settings** in the sidebar, then **Engine**.
3. **Switch on auto-stop.** Under **APPLIES TO ALL MODELS**, turn on **Stop recording on silence**. It is off by default.
4. **Set the pause duration.** Use the **Pause duration** slider to pick how long a silence ends the recording, from half a second (`0.5s`) to five seconds (`5.0s`).

The switch remains enabled, and the menu bar menu confirms **Auto-stop on silence: On**.
