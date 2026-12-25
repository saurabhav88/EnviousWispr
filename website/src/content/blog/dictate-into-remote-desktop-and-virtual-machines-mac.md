---
title: "Dictate Into Remote Desktops and VMs From Mac"
description: "How EnviousWispr handles Apple Screen Sharing, Parallels, UTM, Citrix, Windows App, and RustDesk with Shared Clipboard checks and optional paste shortcuts."
topic: tips-troubleshooting
pubDate: 2026-12-19
updatedDate: 2026-12-25
tags: ["remote desktop", "virtual machines", "screen sharing", "clipboard", "macos"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "dictate into remote desktop mac"
  - "dictate into virtual machine mac"
  - "voice typing parallels utm citrix"
  - "apple screen sharing dictation"
  - "enviouswispr remote desktop"
faqs:
  - question: "Why is Remote desktop paste set to Off (copy only) by default?"
    answer: "Different remote apps and guest systems expect different paste shortcuts, like Ctrl+V for Windows or Linux and Cmd+V for Mac guests or mapped Windows App sessions, and they need guest clipboard sharing enabled. Starting on Off (copy only) prevents sending the wrong keystroke while keeping your text on the Mac clipboard."
  - question: "Do I need to turn on Remote desktop paste for Apple Screen Sharing?"
    answer: "No. With Accessibility permission granted and Paste dictations automatically on, Apple Screen Sharing receives Cmd+V automatically whenever EnviousWispr confirms Edit > Use Shared Clipboard is checked and the shared screen has focus."
  - question: "Why does my dictated text stay on my Mac clipboard after pasting into a VM?"
    answer: "Remote desktop tools need the text on your Mac clipboard so the guest session can read it. Leaving it there also lets you paste again inside the remote window until your next copy or dictation."
  - question: "Can I use Paste Last Dictation or History inside a remote desktop window?"
    answer: "Yes, as long as Accessibility permission is on, even when Remote desktop paste only copies. Click inside the remote screen first, then press Control+Command+V, choose Paste Last Dictation from the menu bar, or pick Paste in History. Both use your current remote paste or Shared Clipboard setting."
---

Dictating into a Windows session over Citrix, a Linux virtual machine in UTM, or another Mac over Screen Sharing often stops cold. macOS can't see inside a remote screen the way it reads a normal text box, so sending `Cmd+V` into a remote window frequently does nothing.

EnviousWispr, a free Mac dictation app (open source under GPLv3), handles remote desktops and virtual machines directly instead of treating them like ordinary Mac windows. Before dictating, keep macOS Accessibility permission allowed, leave **Paste dictations automatically** on under **Dictation Settings** > **Clipboard** (changes apply to the next recording), and click inside the remote screen where you want the text.

| Target app | Default behavior | Optional auto-paste |
| --- | --- | --- |
| **Apple Screen Sharing** | Sends `Cmd+V` when **Use Shared Clipboard** is checked | Automatic regardless of **Remote desktop paste** |
| **Third-party remote & VM apps** | Copies to Mac clipboard (**Off (copy only)**) | Experimental `Ctrl+V (Windows / Linux)` or `Cmd+V (Mac)` |
| **App's own Mac fields** (e.g. launcher box) | Pastes normally like any Mac app | Normal Mac paste |

## Apple Screen Sharing

With **Apple Screen Sharing**, EnviousWispr checks whether your Mac clipboard is actually shared with the remote Mac before pasting:

1. Bring your Screen Sharing window to the front and open **Edit** in the Mac menu bar.
2. Confirm **Use Shared Clipboard** has a checkmark; if it isn't checked, turn it on.
3. Click inside the remote Mac text field and dictate as usual.

When EnviousWispr confirms **Use Shared Clipboard** is on and the shared screen has focus, it sends `Cmd+V` automatically no matter what **Remote desktop paste** is set to.

If **Use Shared Clipboard** is off, EnviousWispr copies your dictation and shows **"Copied. Turn on Shared Clipboard in Screen Sharing"**. If it can't check that menu item, it copies your text and shows **"Copied. Couldn't check Shared Clipboard in Screen Sharing"** so you can paste yourself.

## Parallels, UTM, Citrix, Windows App, and RustDesk

EnviousWispr recognizes major third-party remote desktop and virtual machine clients, including Parallels, UTM, Citrix, Windows App, RustDesk, VMware Fusion, VirtualBox, TeamViewer, AnyDesk, RealVNC, Jump Desktop, Splashtop, Parsec, Omnissa Horizon, and Remotix.

By default, **Remote desktop paste** starts on **Off (copy only)**. Inside a recognized remote screen, EnviousWispr puts your dictation on your Mac clipboard without pressing a paste key. Once per launch, when Accessibility and **Paste dictations automatically** are on (and you haven't muted it), a tip card appears titled **Copied for** plus the app name (or **Copied for remote desktop**), with **Open Settings** and **Don't show again** buttons. It doesn't appear for **Paste Last Dictation** or **Paste** in History; when the card doesn't show, the pill falls back to **"Copied. Paste it yourself."** Inside the client's own native Mac fields, like a launcher's connection name box, EnviousWispr still pastes normally.

To try experimental automatic paste into a guest session:

1. Open **Dictation Settings** > **Clipboard** and find **Remote desktop paste**.
2. Choose **Ctrl+V (Windows / Linux)** or **Cmd+V (Mac)** to match what the remote client expects. Windows App for macOS can map `Cmd+V` to Windows Paste depending on its keyboard settings, so match what your session uses.
3. Confirm clipboard sharing is on inside the remote app or guest OS (for example, SPICE guest tools in a Linux UTM VM, or clipboard sharing in Parallels, VMware Fusion, Citrix, Windows App, or RustDesk).

Click inside the active remote screen before speaking, because an empty connection window in some clients can look like a remote screen. If a client drops the shortcut, paste manually or switch **Remote desktop paste** back to **Off (copy only)**.

## What happens to your clipboard

In normal Mac apps, EnviousWispr restores your previous clipboard after pasting when **Restore clipboard after paste** is on (the default). Inside a recognized remote screen, it leaves your dictation on the Mac clipboard after copying or sending the paste key so the guest session can read it and you can paste again until your next copy or dictation.

You can also send earlier dictations into a remote session. Click inside the remote window first, then press `Control+Command+V` (or choose **Paste Last Dictation** from the menu bar; change the shortcut in **Keybinds**), or open **History** and pick **Paste** from the three-dot menu. Both follow your **Remote desktop paste** choice, or **Use Shared Clipboard** in Apple Screen Sharing, even when **Paste dictations automatically** is off, provided Accessibility permission is on.

Read the full setup notes in [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/), check how normal Mac apps handle your clipboard in [Clipboard Preservation](/help/clipboard-preservation/), or see [Paste Not Working](/help/paste-not-working/) if pastes still aren't landing.
