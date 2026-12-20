---
title: "Auto-Updates"
description: "EnviousWispr checks for new versions on its own, lets you opt into quiet idle updates, and lets you check by hand at any time."
category: "updates-and-source"
section: "Updates"
order: 1
keywords: ["update", "updates", "new version", "upgrade", "auto update", "install updates automatically", "automatic updates", "check for updates", "latest version", "what's new", "update does not appear"]
updated: 2026-12-20
deflection: "can_resolve"
---
EnviousWispr checks for updates by itself in the background. By default, it waits for you to install a new version when you are ready. If you prefer hands-off updates, you can turn on automatic installation while your Mac is idle.

### Choose manual or automatic updates

You can control automatic installation in **App Settings** > **Appearance** with **Install updates automatically**, or with the automatic update checkbox inside the update prompt.

| Setting | What happens when an update arrives |
| --- | --- |
| **Off (default)** | EnviousWispr notifies you with gold lips in the menu bar, a Settings banner, and a macOS notification. If you are 1 release behind, no popup interrupts your work. If you are 2 or more releases behind, EnviousWispr asks once at launch or while your Mac is awake, unlocked, and idle. |
| **On** | EnviousWispr downloads non-critical updates automatically and installs them quietly while your Mac is idle with no EnviousWispr window open. |

When **Install updates automatically** is **Off**, choosing **Remind Me Later** on a prompt keeps the menu bar and Settings cues available without asking again for that version. Choosing **Skip This Version** hides that version across the update prompt, the menu bar cue, and the Settings banner. Critical updates, if ever issued, prompt right away.

### How automatic idle updates work

When **Install updates automatically** is **On**, EnviousWispr waits until all of these are true before restarting into a downloaded update:

- **Mac is awake and idle.** At least 5 minutes have passed with no keyboard or mouse input and no app keeping the display awake. Automatic idle updates can still finish while your display is asleep or your screen is locked, as long as your Mac itself has not gone to full system sleep.
- **No EnviousWispr window is open.** Settings, History, and setup windows must all be closed.
- **No dictation or meeting work is running.** EnviousWispr never restarts during a dictation, a meeting recording, a file transcription, an export, a modal sheet, Quick Add, incomplete initial setup, or a pending clipboard restore.

After an automatic idle update finishes, EnviousWispr reopens quietly in the menu bar without opening its main window.

If an automatic update is already downloaded and waiting for idle time:

- **Install now.** Choose **Check for Updates…** and EnviousWispr asks whether to **Install and Relaunch** now or wait until **Later**.
- **Cancel automatic restart.** Switch **Install updates automatically** back to **Off** in **App Settings** > **Appearance**. EnviousWispr stops the automatic restart right away and shows the menu bar icon cue and Settings banner so you can install whenever you are ready. If an even newer version is published after that download has already been staged, checking for it waits until you install the staged update or quit EnviousWispr.

### Check for updates now

You do not have to wait for the background check. You can start one yourself in either of two places:

- **Menu bar.** Click the EnviousWispr icon in your menu bar and choose **Check for Updates…**.
- **App window.** Click the gift button (**What's New & Updates**) in the window's toolbar, then click **Check for Updates…**. It starts a check at once.

### Keep the menu bar icon unchanged

When an update is ready, the menu bar icon changes to tell you. To keep the icon unchanged, go to **App Settings** > **Appearance** and switch off **Update alert in menu bar**. You can still install updates from the menu bar menu or the gift button.

### An update does not appear

If checking does nothing, or you stay on an old version, the most likely cause is where the app is running from. An app running from a read-only disk image or a temporary location created by macOS cannot replace itself. See [Updates Never Arrive: Move EnviousWispr to Applications](/help/updates-not-arriving-move-to-applications/).

### Where updates come from

Every update is downloaded from the official EnviousWispr release page. The app checks each download's digital signature, which proves it came from Envious Labs and was not changed on the way. An update that fails the check is refused.

### See what changed in an update

The gift button (**What's New & Updates**) in the window's toolbar lists what changed in the version you are on. EnviousWispr never opens it for you. When there is something new to read, the gift icon shimmers until you open it.
