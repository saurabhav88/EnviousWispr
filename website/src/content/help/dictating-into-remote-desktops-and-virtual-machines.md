---
title: "Dictating Into Remote Desktops and Virtual Machines"
description: "How to dictate into Apple Screen Sharing, try remote desktop paste in other remote desktop and virtual machine apps, and paste from your Mac clipboard."
category: "pasting-your-text"
section: "Paste System"
order: 4
keywords: ["remote desktop", "virtual machine", "vm", "screen sharing", "shared clipboard", "utm", "parallels", "vmware fusion", "citrix", "windows app", "microsoft remote desktop", "rustdesk", "copied for remote desktop", "remote desktop paste", "ctrl+v", "paste into windows"]
related: ["paste-not-working", "how-text-gets-pasted-into-your-app", "clipboard-preservation"]
updated: 2026-12-12
deflection: "can_resolve"
---
EnviousWispr recognizes Apple Screen Sharing and many remote desktop and virtual machine apps. When you dictate into the remote screen of one of these apps, EnviousWispr puts your dictation on your Mac clipboard. It can also send a paste shortcut to the remote screen: in Apple Screen Sharing when Shared Clipboard is on, and in other recognized apps when you turn on **Remote desktop paste**. In an app that EnviousWispr does not recognize, it pastes as it does in any Mac app.

For automatic paste, give EnviousWispr the macOS Accessibility permission and leave **Paste dictations automatically** on in **Dictation Settings** > **Clipboard** (it is on by default). Change these settings before you start recording. Before you dictate, click inside the remote screen where you want the text.

## Apple Screen Sharing

**Turn on Shared Clipboard.** With Screen Sharing in front, open **Edit** in your Mac's menu bar. If **Use Shared Clipboard** has no checkmark, choose it to turn it on. When EnviousWispr confirms that Shared Clipboard is on and that the shared screen still has the focus, it sends Cmd+V to the remote Mac. This works whatever **Remote desktop paste** is set to.

If EnviousWispr finds that Shared Clipboard is off, it copies your dictation and shows **Copied. Turn on Shared Clipboard in Screen Sharing**. If EnviousWispr tries to check Shared Clipboard but cannot read it, it copies your dictation and shows **Copied. Couldn't check Shared Clipboard in Screen Sharing**. Turn on Shared Clipboard, then paste the dictation yourself in the remote window.

## Other remote desktop and virtual machine apps

**Remote desktop paste** starts at **Off (copy only)**. With this choice, EnviousWispr copies your dictation for the remote screen of a recognized app and does not send a paste shortcut. A text field that belongs to the remote app itself, such as a connection name, gets a normal paste with any **Remote desktop paste** choice.

With this choice, a finished dictation copied for a recognized third-party remote app can show a card once per app launch. The card needs Accessibility and **Paste dictations automatically** turned on. Its title is **Copied for** followed by the app's name, or **Copied for remote desktop**. **Open Settings** takes you to the setting, and **Don't show again** stops the card. The card does not show for **Paste Last Dictation** or **Paste** in History.

To try automatic paste in a recognized remote desktop or virtual machine app:

1. **Open the setting.** Go to **Dictation Settings** > **Clipboard** and find **Remote desktop paste**.
2. **Choose the paste keys for the remote computer.** Pick **Ctrl+V (Windows / Linux)** for a Windows or Linux computer, or **Cmd+V (Mac)** for a Mac.
3. **Turn on clipboard sharing in the remote app.** The remote desktop or virtual machine app must share your Mac clipboard with the remote computer. In a Linux virtual machine, for example, that can mean installing the SPICE guest tools. Look for a clipboard sharing option in that app's own settings.

In a recognized remote app, EnviousWispr copies your dictation if it detects neither the remote screen nor one of the app's own text fields, as in UTM's home window. In some apps, an empty connection window can look like a remote screen and get the shortcut, so click inside the remote screen first. The card calls this paste experimental. If a paste does not land, paste the dictation yourself in the remote window. To stop future paste shortcuts, set the option back to **Off (copy only)**.

## What happens to your clipboard

When EnviousWispr sends a paste shortcut to a recognized remote screen, or copies your dictation for one, it leaves the dictation on your Mac clipboard. You can paste it again until something else replaces it, such as your next copy or your next dictation.

To paste an earlier dictation, click inside the remote screen first. For your latest dictation, choose **Paste Last Dictation** from the EnviousWispr menu bar icon. For an older one, go straight to History, open the dictation's three-dot menu, and choose **Paste**. For recognized third-party remote screens, both commands use your current **Remote desktop paste** choice, even when **Paste dictations automatically** is off. In Apple Screen Sharing they follow **Use Shared Clipboard**. Both need the macOS Accessibility permission, even when they only copy.
