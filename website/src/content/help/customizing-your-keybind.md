---
title: "Customizing Your Keybind"
description: "Change the keys that start, stop and cancel dictation, and fix a keybind that does not work."
category: "recording-and-keybinds"
section: "Recording"
order: 4
keywords: ["keybind", "dictation stopped when i typed", "other key cancels", "secure input", "keybinds", "hotkey", "shortcut", "keyboard shortcut", "change the key", "how do i change the key", "key combo", "keybinding", "remap", "different key", "globe key", "fn key", "caps lock", "conflicts with another app", "quick add shortcut", "control shift w", "paste last dictation", "copy last dictation", "control command v", "control command c", "keybind not working", "not active", "key already in use", "sticky keys", "one tap", "voice control"]
related: ["adding-a-word-from-your-selection", "escape-recovery", "transcript-history"]
updated: 2026-12-25
deflection: "can_resolve"
---
Your recording keybind is the key or key combination you hold or press to start dictation. EnviousWispr arrives set to the right Option key, and you can change it to any key or combination that suits your hands under **Keybinds**.

### Change the key that starts dictation

1. **Open Keybinds.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and click **Keybinds** in the sidebar.
2. **Select the keybind field.** Click the keys field (labeled **Change**) in the **Start / stop recording** row.
3. **Press your new keys.** Press the key or combination you want to use.

The new keybind saves immediately and appears inside the field (with a **Reset to default** button below if you change from Right Option). Click into any text field and press it to confirm it starts recording.

### Which keys can I use?

You can assign almost any key or combination that fits how you work:

| Keybind style | Example | Trade-off |
| :--- | :--- | :--- |
| **A key with modifiers** | Option+Space, Control+D | Avoids single-key conflicts, though it does not support Hold + Space hands-free locking. |
| **A modifier on its own** | Right Option, Left Control | Keeps your hand on the home keys and supports Hold + Space locking; requires Accessibility permission. |
| **The Globe key on its own** | 🌐 Globe (labelled Fn on some keyboards) | Dedicated single key; may trigger macOS emoji, input switch or Apple Dictation unless freed in System Settings. |

When choosing the Globe key, press **Globe** by itself rather than combining it with another key.

### Use the Globe key without macOS interfering

macOS may already use the Globe key to switch keyboard languages, open the emoji picker or start its own dictation. To stop macOS from running its own action when you press Globe:

1. **Open Keyboard settings.** Open **System Settings** and click **Keyboard** in the sidebar.
2. **Disable the Globe key action.** Click the **Press 🌐 key to** menu and choose **Do Nothing**.

Your Globe key stays set as your dictation keybind either way; this setting only stops macOS from running its own action at the same time.

### Does the key change between push to talk and toggle mode?

No. Your recording keybind stays the same in [Push-to-Talk Mode](/help/push-to-talk-mode/) and [Toggle Mode](/help/toggle-mode/). Switching modes changes how presses start and stop recording, never which key you press.

If holding a key down is uncomfortable, **Toggle** mode asks less of your hand: one press starts recording and the next press stops it, so nothing has to be held.

### Use a single Option or Control key with macOS Sticky Keys

With macOS Sticky Keys on, tapping Option or Control latches the key instead of pressing it normally. EnviousWispr includes a switch that turns each tap into a start or stop command.

1. **Turn on macOS Sticky Keys.** Enable Sticky Keys in **System Settings** > **Accessibility** > **Keyboard**.
2. **Choose Toggle.** In **Keybinds**, set **Recording mode** to **Toggle**.
3. **Choose Option or Control.** Set **Start / stop recording** to a single Option or Control key, left or right.
4. **Turn on the switch.** Switch on **Sticky Keys: one tap starts and stops**, which appears below **Start / stop recording**.

The switch is off unless you turn it on. To make it appear the first time, turn on macOS Sticky Keys, choose **Toggle** for **Recording mode**, and set **Start / stop recording** to a single Option or Control key. While it is on, it stays visible on the page, and a status line below it tells you if your mode or keybind needs adjusting.

While **Sticky Keys: one tap starts and stops** is on:

- **Each tap starts or stops recording:** Tap once to start and tap once more to stop.
- **Both sides count:** Both the left and right keys of that modifier act as your recording key, so another EnviousWispr keybind using the opposite side becomes inactive.
- **Voice Control works too:** Option or Control triggered through macOS Voice Control starts and stops recording the same way.
- **Paste still works:** A latched or locked Option or Control key does not block EnviousWispr from pasting your text.
- **Sticky Keys can go off:** Even if you turn macOS Sticky Keys off later, both sides of your recording key keep starting and stopping recording until you switch this setting off.

If Option or Control was already latched or locked before EnviousWispr started listening, tap it once or twice to clear it first.

### Pressing another key right after your keybind

When your **Push to Talk** keybind is a modifier key used on its own, pressing another ordinary key during the first second can dismiss the recording. Keys matching an eligible configured EnviousWispr shortcut are exempt. A dismissed recording is discarded immediately: nothing is pasted or saved, even with **Escape Recovery** on.

After the first second, extra keys do not dismiss the recording. Locked hands-free recordings and **Toggle** mode are not affected.

Pressing **Space** while holding only your recording modifier locks hands-free recording instead of dismissing, including during the first second. See [Hands-Free Mode (Long Dictation)](/help/hands-free-mode-long-dictation/).

For a bare-modifier **Push to Talk** keybind, if an ordinary key is already held down before you press your keybind, the new recording will not start. Release that key, then press your keybind again.

macOS Secure Input stops the key listener from seeing ordinary keys, so this accidental-typing guard is unavailable while Secure Input is active. When EnviousWispr detects that Secure Input affects a qualifying dictation, it can show a short notice; it checks about every five seconds, so a brief Secure Input window can go unnoticed while bare-modifier dictation continues normally.

### Change the cancel key

Pressing your cancel keybind (Escape by default) ends the current recording without pasting anything.

1. **Open Keybinds.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and click **Keybinds** in the sidebar.
2. **Select the cancel field.** Click the keys field (labeled **Change**) in the **Cancel recording** row.
3. **Press your new key.** Press the key you want to use.

**Escape Recovery** is on by default unless you switch it off, so your cancel keybind keeps the recording in History for 24 hours and offers to paste it back rather than discarding it immediately. See [Escape Recovery](/help/escape-recovery/).

### Change the Quick Add key

Under **Shortcuts** on the **Keybinds** page, **Add selected word to Dictionary** defaults to **Control Shift W**. Highlight a misheard word anywhere on your Mac and press it to open the panel that adds the right spelling to your dictionary.

1. **Open Keybinds.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and click **Keybinds** in the sidebar.
2. **Select the Quick Add field.** Under **Shortcuts**, click the **Change** field on the **Add selected word to Dictionary** row.
3. **Press your new keys.** Press the combination you want to assign.

See [Adding a Word From Your Selection](/help/adding-a-word-from-your-selection/).

### Paste or copy my last dictation

Two shortcuts sit under **Shortcuts** in **Keybinds** so you can reuse your latest dictation without repeating yourself:

- **Paste last dictation:** Defaults to **Control Command V**. Pastes your last dictation directly into the app you are currently using.
- **Copy last dictation:** Defaults to **Control Command C**. Copies your last dictation to your clipboard so you can paste it anywhere with Cmd+V.

The menu bar menu also includes **Paste Last Dictation**, showing the beginning of the text below it. See [History](/help/transcript-history/) for which dictation counts as the last one.

An active EnviousWispr shortcut can take precedence over the same shortcut in another app. For example, Terminal uses Control Command V for Paste Escaped Text and Final Cut Pro uses Control Command C; if you rely on those, change your shortcuts here.

### Why a key combination will not save

A keybind box refuses certain combinations and shows a message beneath the field explaining why:

- **Keys already assigned to another EnviousWispr keybind on the page.**
- **Modifier conflicts with another EnviousWispr keybind,** such as assigning a chord that starts with a higher-priority keybind's single modifier key (or assigning **Cancel recording** to a single modifier used at the start of an optional recording chord).
- **Reserved standard Mac shortcuts** such as Cmd+C, Cmd+V and Cmd+Q, so a dictation keybind cannot break copying, pasting or quitting.

Choose a combination that is not reserved and does not duplicate or conflict with another EnviousWispr keybind.

### A keybind says Not active

A secondary row also conflicts if it includes a single modifier key that a higher-priority keybind uses on its own. For example, if you set your recording keybind to Right Command, both Last Dictation defaults (which include Command) conflict.

The recording keybind wins, and the displaced row displays **Not active** alongside the name of the keybind using its keys. Click that row's field and choose a different combination.

### My keybind does nothing

If **Keybinds** warns beneath a field that macOS says the key combination is already taken, choose a different combination there.

If a keybind does nothing and no warning appears, another app or a macOS shortcut may already claim the same keys; try a different combination.

A modifier key used on its own as a keybind, such as Right Option or Globe, also requires the Accessibility permission. If a bare modifier keybind does nothing, see [Accessibility Permission Not Working](/help/accessibility-permission-not-working/).
