---
title: "Accessibility Permission Not Working"
description: "How to fix the Accessibility permission EnviousWispr needs to type into your apps."
category: "troubleshooting"
section: "Permissions"
order: 1
keywords: ["accessibility not working", "permission wont stick", "toggle keeps turning off", "already allowed but still broken", "granted but not working", "reset permission", "auto-paste needs accessibility", "accessibility warning", "switch is on but nothing pastes", "fix now", "shortcut not responding", "choose apps", "override system protections", "macos 27.3", "dictation key is blocked"]
related: ["granting-permissions-microphone-accessibility-and-automation", "paste-not-working"]
updated: 2026-12-12
deflection: "show_but_always_send"
---
EnviousWispr uses the Accessibility permission to recognize a modifier key used on its own as a keybind, such as Right Option or Globe, and to put your finished text into whatever app you are working in. Without it, such a keybind does not respond, and with any other keybind your words are transcribed but nothing is pasted.

### Turn on the Accessibility permission

1. **Open Permissions.** In EnviousWispr, open **App Settings** > **Permissions**.
2. **Click Open System Settings.** Click it in the **Accessibility** row. macOS asks about EnviousWispr, or System Settings opens on the list where its switch lives.
3. **Turn EnviousWispr on.** Switch EnviousWispr on in that list.

The **Auto-paste needs Accessibility** notice has a **Grant** button that does the same thing. If you allowed EnviousWispr before or finished Setup and the app still reads the permission as off, the button can first clear EnviousWispr's own old entry from the list, so the switch you turn on is one macOS recognizes. No other app's entry changes.

Check that the **Accessibility** row shows **Allowed**. Then try your recording keybind. If automatic paste is on, place the cursor in a text box and try a dictation.

In System Settings, the list is **Privacy & Security** > **Accessibility** on macOS 14 to 26, and **Privacy & Security** > **Device Control and Data Access** on macOS 27.0 to 27.2.

### Accessibility stopped working after it was on

macOS can turn a permission off while an app is running, and a system update sometimes does exactly that. EnviousWispr notices and warns you. It can show the **Auto-paste needs Accessibility** notice once per launch, a **Paste needs Accessibility permission.** banner above your History, and a warning in the menu bar menu. If you dismissed the missing-permission warning, a blocked paste shows **Copied** instead. The banner and menu warning stay hidden until the permission is turned off again or you reopen EnviousWispr while it is still off. The banner's **Fix Now** and the menu warning open **App Settings** > **Permissions**. Then follow the steps above.

### The switch is on but nothing pastes

Open **App Settings** > **Permissions** and look at the **Accessibility** row. It shows what EnviousWispr sees, which can differ from the switch in System Settings.

- **Open System Settings:** EnviousWispr does not have the permission, even if the switch looks on. Click the button and turn EnviousWispr on, as in the steps above.
- **Fix Now:** your dictation shortcut is stuck. See the next section.
- **Uh oh! Let's fix your permission.:** macOS gave EnviousWispr limited access. See the macOS 27.3 section below.
- **Allowed:** EnviousWispr has the permission. Check the other causes in [_Paste Not Working?_](/help/paste-not-working/).

### My dictation shortcut stopped responding

Sometimes Accessibility reads as allowed but your keybind no longer responds. The menu bar menu then shows **Shortcut not responding: fix Accessibility**, which opens **App Settings** > **Permissions**.

1. **Click Fix Now.** Click it in the **Accessibility** row, or on the banner above your History. EnviousWispr tries one restart to repair the shortcut. If EnviousWispr is busy, for example recording a dictation, processing a meeting or transcribing a file, it waits until that work finishes. It does not show a waiting message. If it cannot restart, it opens the permission list in System Settings.
2. **If it still does not respond.** The note under the row changes to tell you to turn EnviousWispr off and on again. Click **Fix Now** to open the permission list in System Settings. Turn EnviousWispr off, then turn it on again.

### macOS 27.3: Accessibility is set to Choose Apps

From macOS 27.3, macOS can allow Accessibility with **Choose Apps**. With that choice, EnviousWispr cannot hear a modifier key used on its own as your keybind, and with a key combination, pasting fails in some apps. EnviousWispr warns you with **Your dictation key is blocked.** or **Paste is blocked in some apps.**, in the menu bar menu and above your History. Both open **App Settings** > **Permissions**.

There, the **Accessibility** row shows **Uh oh! Let's fix your permission.** with four steps:

1. **Click Open Settings.**
2. **Remove EnviousWispr.** Select EnviousWispr and click **−** to remove it.
3. **Add it again.** Click **+** and add EnviousWispr again.
4. **Click Override System Protections.** This is how EnviousWispr hears your key and pastes into the app you are using.

After step 4, EnviousWispr refreshes its keyboard listener when it detects full access. If it still detects limited access, it may restart once. If the shortcut still does not respond, quit and reopen EnviousWispr.

From macOS 27.3, the row may say **Checking permissions…** for a moment while EnviousWispr checks which kind of access macOS gave it. EnviousWispr may also restart once by itself right after you first allow Accessibility.

### Where my text goes when it cannot paste

When EnviousWispr cannot paste, it copies your text to the clipboard instead and tells you it has done so. Press Cmd+V to put the text into your document yourself. Your dictation is not lost.
