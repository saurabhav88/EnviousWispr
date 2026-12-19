---
title: "Dictate Into Remote Desktops and VMs From Mac"
description: "How EnviousWispr 2.6.3 handles Apple Screen Sharing, Parallels, UTM, Citrix, Windows App, and RustDesk so your dictated text reaches remote sessions."
topic: tips-troubleshooting
pubDate: 2026-12-19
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
    answer: "Remote apps and guest systems accept different paste shortcuts, such as Ctrl+V on many Windows or Linux sessions or Cmd+V on Mac guests and in Windows App when mapped to Windows Paste, and need clipboard sharing turned on inside the remote session. Defaulting to Off (copy only) avoids sending the wrong keystroke while placing your dictation on the Mac clipboard."
  - question: "Do I need to turn on Remote desktop paste for Apple Screen Sharing?"
    answer: "No. With Accessibility permission granted and Paste dictations automatically on, Apple Screen Sharing receives Cmd+V automatically whenever EnviousWispr confirms Edit > Use Shared Clipboard is checked and the shared screen has focus, regardless of your Remote desktop paste setting."
  - question: "Why does my dictated text stay on my Mac clipboard after pasting into a VM?"
    answer: "Remote desktop tools need the text on your Mac clipboard so the guest session can read it. Leaving it there also lets you paste again inside the remote window until your next copy or dictation."
  - question: "Can I use Paste Last Dictation or History inside a remote desktop window?"
    answer: "Yes, as long as Accessibility permission is granted (even when the setting only copies). Click inside the remote screen first, then trigger Paste Last Dictation with Control+Command+V or the menu bar, or choose Paste from History. Both follow your Remote desktop paste setting or Apple Screen Sharing Shared Clipboard check, even if automatic paste is off."
---

Dictating into a Windows session over Citrix, a Linux virtual machine in UTM, or another Mac over Screen Sharing usually hits a wall. macOS Accessibility cannot inspect a remote screen's pixels as a native text field, and sending `Cmd+V` into a remote window often does nothing.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs on macOS 14 Sonoma or later, licensed under GPLv3, with a separate free Android app. Version 2.6.3 adds dedicated remote desktop and virtual machine handling in the Mac app.

Before dictating, keep macOS Accessibility permission allowed, leave **Paste dictations automatically** on under **Dictation Settings** > **Clipboard**, and click inside the remote screen where your cursor belongs.

## Apple Screen Sharing: automatic Cmd+V with Shared Clipboard

With **Apple Screen Sharing**, EnviousWispr checks whether your Mac clipboard is actually shared with the remote Mac before pasting:

1. Bring your Screen Sharing window to the front and open **Edit** in the Mac menu bar.
2. Confirm **Use Shared Clipboard** has a checkmark.
3. Click inside the remote Mac text field and dictate as usual.

When EnviousWispr confirms **Use Shared Clipboard** is on and the shared screen has focus, it sends **Cmd+V** automatically regardless of your **Remote desktop paste** setting.

If **Use Shared Clipboard** is off, EnviousWispr copies your dictation and shows **"Copied. Turn on Shared Clipboard in Screen Sharing"**. If it cannot read the menu state, it copies your text and shows **"Copied. Couldn't check Shared Clipboard in Screen Sharing"** so you can paste manually.

## Parallels, UTM, Citrix, Windows App, and RustDesk

EnviousWispr recognizes major third-party remote desktop and virtual machine clients, including Parallels, UTM, Citrix, Windows App, and RustDesk. It also recognizes VMware Fusion, VirtualBox, TeamViewer, AnyDesk, RealVNC, Jump Desktop, Splashtop, Parsec, and Omnissa Horizon.

Out of the box, **Remote desktop paste** starts on **Off (copy only)**:

- Inside a recognized remote screen, EnviousWispr copies your dictation to your Mac clipboard without pressing a paste shortcut.
- Once per launch, when automatic paste is on, a quiet tip card can appear with **Open Settings** and **Don't show again**. Its title reads **Copied for** plus the app name, or **Copied for remote desktop**.
- Inside the client's own native Mac fields, such as a connection name box in a launcher, EnviousWispr still pastes normally.

To turn on experimental automatic paste into a guest session:

1. Open **Dictation Settings** > **Clipboard** and locate **Remote desktop paste**.
2. Choose the shortcut the remote client accepts: **Ctrl+V (Windows / Linux)** or **Cmd+V (Mac)**. Check how your client maps Mac keys. For example, Windows App for macOS can map `Cmd+V` to Windows Paste, so pick whichever matches what your client expects.
3. Confirm clipboard sharing is on inside the remote app or guest system. Examples include installing SPICE guest tools in a Linux VM under UTM, or turning on clipboard sharing in Parallels, VMware, Citrix, Windows App, or RustDesk.

Click inside the active remote screen before speaking, because an empty connection window in some clients can look like a remote screen. If a client drops the paste shortcut, paste manually or switch **Remote desktop paste** back to **Off (copy only)**.

## Clipboard behavior and reusing earlier dictations

In normal Mac apps, EnviousWispr saves and restores your previous clipboard around each paste when **Restore clipboard after paste** is on, which is the default. Inside a recognized remote screen, EnviousWispr leaves your dictation on the Mac clipboard after copying or sending the paste shortcut. That lets the guest session read it and lets you paste again until your next copy or dictation.

You can also send earlier dictations into a remote session. Click inside the remote window first, then use **Paste Last Dictation** (`Control+Command+V` or from the menu bar) or open **History** and pick `···` > **Paste**. Both follow your **Remote desktop paste** choice, or **Use Shared Clipboard** in Apple Screen Sharing, even when **Paste dictations automatically** is off, provided Accessibility permission is granted.

Read full setup notes in [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/). See how normal Mac apps keep your clipboard intact in [Clipboard Preservation](/help/clipboard-preservation/), or check [Paste Not Working](/help/paste-not-working/) if permissions need a reset.
