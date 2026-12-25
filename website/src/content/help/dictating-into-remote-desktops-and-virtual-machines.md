---
title: "Dictating Into Remote Desktops and Virtual Machines"
description: "How to dictate into Apple Screen Sharing, try remote desktop paste in other remote desktop and virtual machine apps, and paste from your Mac clipboard."
category: "pasting-your-text"
section: "Paste System"
order: 4
keywords: ["remote desktop", "virtual machine", "vm", "screen sharing", "shared clipboard", "utm", "parallels", "vmware fusion", "citrix", "windows app", "microsoft remote desktop", "rustdesk", "copied for remote desktop", "remote desktop paste", "ctrl+v", "paste into windows"]
related: ["paste-not-working", "how-text-gets-pasted-into-your-app", "clipboard-preservation"]
updated: 2026-12-25
deflection: "can_resolve"
---
EnviousWispr recognizes Apple Screen Sharing and common remote desktop and virtual machine apps. When you dictate into the remote screen of a recognized app, EnviousWispr places your dictation on your Mac clipboard and can also send a paste shortcut to the remote window:

| Target app | Default behavior | How to paste automatically |
| :--- | :--- | :--- |
| **Apple Screen Sharing** | Automatically sends Cmd+V when **Use Shared Clipboard** is on. | Enable **Edit** > **Use Shared Clipboard** in Screen Sharing. |
| **Third-party remote or VM apps** | Copy-only (**Off (copy only)**) until you pick a remote shortcut. | Set **Remote desktop paste** to **Ctrl+V (Windows / Linux)** or **Cmd+V (Mac)**. |
| **Unrecognized apps** | Pastes like any ordinary Mac app. | No extra setup beyond normal paste settings. |

For automatic paste to work, give EnviousWispr the macOS Accessibility permission and keep **Paste dictations automatically** on in **Dictation Settings** > **Clipboard** (on by default). Change any clipboard or remote paste setting before you start recording, and click inside the remote screen where you want the text before dictating.

## Apple Screen Sharing

Turn on Shared Clipboard in Apple Screen Sharing so EnviousWispr can send Cmd+V directly to the remote Mac.

1. **Bring Screen Sharing to the front.** Switch to your Apple Screen Sharing window.
2. **Open the Edit menu.** Click **Edit** in your Mac's menu bar.
3. **Turn on Use Shared Clipboard.** If **Use Shared Clipboard** has no checkmark, select it to turn it on.

When EnviousWispr confirms Shared Clipboard is on and the remote screen still has focus, it sends Cmd+V regardless of your **Remote desktop paste** setting.

If EnviousWispr detects that Shared Clipboard is off, it copies your dictation and shows **Copied. Turn on Shared Clipboard in Screen Sharing**. If it cannot verify the Shared Clipboard menu state, it copies your dictation and shows **Copied. Couldn't check Shared Clipboard in Screen Sharing**. Turn on Shared Clipboard, then paste your dictation manually inside the remote window.

## Other remote desktop and virtual machine apps

**Remote desktop paste** starts at **Off (copy only)**. With this default, EnviousWispr copies your dictation when you target the remote screen of a recognized app and does not send a paste shortcut. A text field belonging to the remote app's own interface, such as a connection name box, still receives a normal Mac paste under every **Remote desktop paste** option.

While **Remote desktop paste** is **Off (copy only)**, a dictation copied for a recognized third-party remote app can show a one-time-per-launch card if Accessibility and **Paste dictations automatically** are on. Its title reads **Copied for** followed by the app's name (or **Copied for remote desktop**), with **Open Settings** to jump to the setting and **Don't show again** to dismiss it permanently. The card does not appear for **Paste Last Dictation** or **Paste** in History.

To try automatic paste in a recognized remote desktop or virtual machine app:

1. **Open Clipboard settings.** Go to **Dictation Settings** > **Clipboard** and locate **Remote desktop paste**.
2. **Choose the paste keys for the remote computer.** Select **Ctrl+V (Windows / Linux)** for a Windows or Linux guest, or **Cmd+V (Mac)** for a Mac guest.
3. **Turn on clipboard sharing in the remote app.** Make sure the remote desktop or virtual machine app shares your Mac clipboard with the remote session. In a Linux virtual machine, for example, this often requires installing the SPICE guest tools. Check that app's own settings for clipboard sharing.

Your chosen option stays visible in the **Remote desktop paste** picker, and your next dictation into a recognized remote screen sends that paste shortcut automatically.

In a recognized remote app, EnviousWispr copies your dictation without pasting if it detects neither the remote screen nor one of the app's own text fields, such as UTM's home window. In some apps an empty connection window can appear as a remote screen and trigger the paste shortcut, so always click inside the active remote screen first. Because the card notes that remote paste is experimental, paste manually if a delivery misses, or switch **Remote desktop paste** back to **Off (copy only)** to stop sending paste shortcuts.

## What happens to your clipboard

When EnviousWispr sends a paste shortcut to a recognized remote screen or copies your dictation for one, it leaves the finished dictation on your Mac clipboard instead of restoring your previous clipboard. You can paste it again until something else replaces it, such as your next copy or your next dictation.

To paste an earlier dictation into a remote window, click inside the remote screen first:

- **Latest dictation:** Click the EnviousWispr icon in your menu bar and choose **Paste Last Dictation**.
- **Older dictation:** Open **History**, click the **···** menu on the dictation card, and choose **Paste**.

For recognized third-party remote screens, both commands follow your current **Remote desktop paste** setting even when **Paste dictations automatically** is off. In Apple Screen Sharing, both follow **Use Shared Clipboard**. Both commands require the macOS Accessibility permission, even when they only copy.
