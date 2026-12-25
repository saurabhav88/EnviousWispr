---
title: "Auto-Updates"
description: "EnviousWispr checks for new versions in the background, lets you opt into quiet idle updates, and lets you check by hand."
category: "updates-and-source"
section: "Updates"
order: 1
keywords: ["update", "updates", "new version", "upgrade", "auto update", "install updates automatically", "automatic updates", "check for updates", "latest version", "what's new", "update does not appear"]
updated: 2026-12-25
deflection: "can_resolve"
---
EnviousWispr checks for updates by itself in the background. By default, it waits for you to install a new version when you are ready. If you prefer hands-off updates, you can turn on automatic installation while your Mac is idle.

### Choose manual or automatic updates

You can control automatic installation in **App Settings** > **Appearance** with **Install updates automatically**, or with the automatic update checkbox inside the update prompt.

| Setting | What happens when an update arrives |
| --- | --- |
| **Off (default)** | EnviousWispr can tell you with gold lips in the menu bar, a Settings banner, and a macOS notification. The menu bar alert and the notification depend on your settings. When a background check finds 1 new release for your Mac, no popup interrupts your work. When it finds 2 or more new releases for your Mac, EnviousWispr can ask once for that version at launch or while your Mac is awake, not locked, and idle. |
| **On** | EnviousWispr downloads non-critical updates automatically and installs them quietly while your Mac is idle with no EnviousWispr window open. |

When **Install updates automatically** is **Off**, **Remind Me Later** closes the update prompt and leaves the menu bar and Settings cues in place. **Skip This Version** clears those cues and skips that version in background checks. **Check for Updates…** can still offer it again. Critical updates, if ever issued, use the update prompt and do not wait for the 2-release rule.

### How automatic idle updates work

When **Install updates automatically** is **On**, EnviousWispr waits until all of these are true before restarting into a downloaded update:

- **Mac is awake and idle.** There has been no keyboard or mouse input for at least 5 minutes, and nothing is keeping the display awake right now. The display may be asleep and the screen may be locked, as long as your Mac itself has not gone to full system sleep.
- **No EnviousWispr window is open.** Close the main EnviousWispr window, Setup, and any separate transcript windows. Minimized windows still count as open.
- **No work is running.** Automatic restarts wait for dictation, recording recovery, meeting recording and processing, file transcription and speaker labeling, and exports. They also wait while you edit a shortcut, have a dialog, sheet, or Quick Add open, still need to finish Setup, or have a pending clipboard restore.

After an automatic idle update finishes, EnviousWispr reopens quietly in the menu bar without opening its main window.

If an automatic update is already downloaded and waiting for idle time:

- **Install now.** Choose **Check for Updates…**. Click **Install and Relaunch** to install as soon as it is safe to restart, or **Later** to close the prompt.
- **Cancel the automatic restart.** Turn off **Install updates automatically** in **App Settings** > **Appearance**. The downloaded update stays ready and can still install when you quit EnviousWispr. While it waits, **Check for Updates…** offers to install it before it checks for a newer version.

### Check for updates now

You do not have to wait for the background check. You can start one yourself in either of two places:

- **Menu bar.** Click the EnviousWispr icon in your menu bar and choose **Check for Updates…**.
- **App window.** Click the gift button (**What's New & Updates**) in the window's toolbar, then click **Check for Updates…**. If an update is already downloaded and waiting, this opens its install prompt instead.

### Keep the menu bar icon unchanged

When an update is ready, the menu bar icon changes to tell you. To keep the icon unchanged, go to **App Settings** > **Appearance** and switch off **Update alert in menu bar**. You can still install updates from the menu bar menu or the gift button.

### An update does not appear

If EnviousWispr is running from a disk image or a temporary copy created by macOS, move it to Applications and open it there. An app running from a read-only disk image or a temporary location cannot replace itself. See [Updates Never Arrive: Move EnviousWispr to Applications](/help/updates-not-arriving-move-to-applications/).

### Where updates come from

Every update is downloaded from the official EnviousWispr release page. The app checks each download's digital signature, which proves it came from Envious Labs and was not changed on the way. An update that fails the check is refused.

### See what changed in an update

The gift button (**What's New & Updates**) in the window's toolbar lists what changed in the version you are on. EnviousWispr never opens it for you. The gift icon turns rainbow when there are unread release notes. It shimmers when Reduce Motion is off and the window is active.
