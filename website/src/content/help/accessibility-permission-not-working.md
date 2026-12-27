---
title: "Accessibility Permission Not Working"
description: "How to fix the Accessibility permission EnviousWispr needs to type into your apps."
category: "troubleshooting"
section: "Permissions"
order: 1
keywords: ["accessibility not working", "permission wont stick", "toggle keeps turning off", "already allowed but still broken", "granted but not working", "reset permission", "auto-paste needs accessibility", "accessibility warning", "switch is on but nothing pastes", "fix now", "shortcut not responding", "choose apps", "override system protections", "macos 27.3", "dictation key is blocked", "system & app protection override"]
related: ["granting-permissions-microphone-accessibility-and-automation", "paste-not-working"]
updated: 2026-12-27
deflection: "show_but_always_send"
---
EnviousWispr uses the Accessibility permission to recognize a modifier key used on its own as a keybind, such as Right Option or Globe, and to put your finished text into whatever app you are working in. Without it, such a keybind does not respond, and with any other keybind your words are transcribed but nothing is pasted.

### Turn on the Accessibility permission

1. **Start in EnviousWispr.** In Setup, allow the microphone first, then click **Open Settings** (or **Open again** if shown) under **Accessibility**. If you see **Uh oh! Let's fix your permission.**, jump to **macOS 27.3: Accessibility is set to Choose Apps** below. After Setup, open **App Settings** > **Permissions** and click **Open System Settings** on the **Accessibility** row; if the row shows anything else, skip to **The switch is on but nothing pastes** below.
2. **Find the list for your macOS version.** macOS may ask for permission or open System Settings automatically. If nothing opens, open **System Settings** and go to the path for your macOS version:

| macOS version | System Settings path | How to allow EnviousWispr |
|---|---|---|
| **macOS 14 to 26** | **Privacy & Security** > **Accessibility** | Find EnviousWispr and switch it on (or click **+** and add it from **Applications**) |
| **macOS 27.0 to 27.2** | **Privacy & Security** > **Device Control and Data Access** | Find EnviousWispr and switch it on (or click **+** and add it from **Applications**) |
| **macOS 27.3 and later** | **Privacy & Security** > **System & App Protection Override** | Add EnviousWispr with **+**, then choose **Override System Protections** or **Choose Apps** |

3. **Turn EnviousWispr on.** On macOS 14 to 27.2, find EnviousWispr in the list, add it from **Applications** with **+** if missing, and switch it on. On macOS 27.3 and later, there is no switch in the list; follow the steps below instead.

**On macOS 27.3 and later**, you add EnviousWispr and choose how much it can control:

- **Override System Protections** lets EnviousWispr control your Mac and apps. Apple says an app with this broad access can see every window and capture every keystroke. EnviousWispr asks for it so it can listen for a modifier key used on its own, such as Right Option, and paste your dictation automatically.
- **Choose Apps** lets EnviousWispr control only the apps you pick. A key combination still starts dictation, but a modifier key used on its own does not respond, and automatic paste can fail in some apps.

You can also close System Settings without adding EnviousWispr. Without Accessibility, a modifier key used on its own does not respond and nothing is pasted. Setup continues only when EnviousWispr has full access. Apple explains both choices and how to limit access later in [its support article](https://support.apple.com/en-us/149699).

1. **Add EnviousWispr.** Click **+** below the list. If a menu appears, click **Choose App…**. In **Applications**, select **EnviousWispr** and click **Add**.
2. **Choose how much access to grant.** To finish Setup, click **Override System Protections**. After Setup, you can click **Choose Apps** instead and follow what macOS shows to pick the apps.
3. **For Override System Protections, review and allow.** Read what macOS allows. If you agree, click **OK** beside each item. Scroll down if needed, then click **Allow System & App Protection Override** and confirm on your Mac.

In Setup, a small guide with these steps can appear beside System Settings or inside the Setup window.

The **Auto-paste needs Accessibility** notice also has a **Grant** button. If you allowed EnviousWispr before or finished Setup and it still sees the permission as off, **Grant** can clear EnviousWispr's old entry from the list first without changing any other app's entry. After clicking **Grant**, follow the System Settings steps above for your macOS version.

When you finish, check the **Accessibility** row in **App Settings** > **Permissions**. **Allowed** means EnviousWispr currently sees full access. Then try your recording keybind, or place the cursor in a text box and dictate to confirm automatic paste works.

### Accessibility stopped working after it was on

macOS can turn a permission off while an app is running, and a system update sometimes does exactly that. When EnviousWispr notices, it shows the **Auto-paste needs Accessibility** notice once per launch, a **Paste needs Accessibility permission.** banner above your **History**, and a warning in the menu bar menu.

If you dismissed the missing-permission warning, a blocked paste shows **Copied** instead. The banner and menu warning stay hidden until the permission is turned off again or you reopen EnviousWispr while it is still off. Clicking **Fix Now** on the banner or the menu bar warning opens **App Settings** > **Permissions**, where you can follow the steps above.

### The switch is on but nothing pastes

Open **App Settings** > **Permissions** and look at the **Accessibility** row. It shows what EnviousWispr sees, which can differ from what System Settings shows.

| Row status | What it means and what to do |
|---|---|
| **Open System Settings** | EnviousWispr has not confirmed that Accessibility is granted, even if System Settings shows it as allowed. Click the button and follow the steps above for your macOS version. |
| **Fix Now** | Your dictation shortcut stopped responding. See **My dictation shortcut stopped responding** below. |
| **Uh oh! Let's fix your permission.** | macOS gave EnviousWispr limited access (**Choose Apps**). See **macOS 27.3: Accessibility is set to Choose Apps** below. |
| **Checking permissions…** | Wait for EnviousWispr to finish checking, then follow the step for what the row shows. |
| **Allowed** | EnviousWispr currently sees full access. Check the other causes in [Paste Not Working?](/help/paste-not-working/). |

### My dictation shortcut stopped responding

Sometimes Accessibility reads as allowed but your keybind no longer responds. The menu bar menu then shows **Shortcut not responding: fix Accessibility**, which opens **App Settings** > **Permissions**.

1. **Click Fix Now.** Click **Fix Now** in the **Accessibility** row or on the banner above your **History**. EnviousWispr tries one restart to repair the shortcut; if it is busy recording, processing a meeting, or transcribing a file, it waits silently until that work finishes. If it cannot restart, it opens the permission list in System Settings.
2. **Recheck the Accessibility row if it still fails.** If the note tells you to turn EnviousWispr off and on again, click **Fix Now** to open System Settings. On macOS 14 to 27.2, turn EnviousWispr off and back on; on macOS 27.3 and later, check **Uh oh! Let's fix your permission.** below or match whatever state the row shows. If the shortcut still fails, click the bug button beside **Dictate** and tell us what the row shows; see [Sending Feedback From the App](/help/sending-feedback/).

### macOS 27.3: Accessibility is set to Choose Apps

From macOS 27.3, macOS can allow Accessibility with **Choose Apps**. With that choice, EnviousWispr cannot hear a modifier key used on its own as your keybind, and with a key combination, pasting fails in some apps. EnviousWispr warns you with **Your dictation key is blocked.** or **Paste is blocked in some apps.** in the menu bar menu and above your **History**; both open **App Settings** > **Permissions**.

Setup continues only with full access. If you already finished Setup, you can keep **Choose Apps**. To switch to full access instead, check the **Accessibility** row in Setup or **App Settings** > **Permissions**.

If you already chose **Override System Protections** and still see **Uh oh! Let's fix your permission.**, give EnviousWispr a moment to restart by itself. If the message stays, quit and reopen EnviousWispr, then check the row again.

When **Uh oh! Let's fix your permission.** appears under **Accessibility**, follow the four steps shown in the box:

1. **Click Open Settings.** Open **System & App Protection Override** in System Settings.
2. **Remove EnviousWispr.** Select EnviousWispr and click **−** to remove it.
3. **Add it again.** Click **+** and add EnviousWispr again.
4. **Click Override System Protections.** Review what macOS allows and click **Allow System & App Protection Override** to finish.

These steps stay on screen until access works, so removing EnviousWispr from the list does not make them disappear.

After step 4, EnviousWispr may need to restart to finish. When a restart is needed, the box shows **Almost done** and **EnviousWispr will restart by itself to finish.** You do not need to do anything. If the box shows **If nothing changes, quit and reopen EnviousWispr.**, or if the shortcut still does not respond, quit and reopen the app.

From macOS 27.3, the row may say **Checking permissions…** for a moment while EnviousWispr checks which kind of access macOS gave it. EnviousWispr may also restart once by itself right after you first allow Accessibility.

### Where my text goes when it cannot paste

When EnviousWispr cannot paste, it copies your text to the clipboard instead and tells you it has done so. Press Cmd+V to put the text into your document yourself. Your dictation is not lost.
