---
title: "Dictate Into Remote Desktops and VMs From Mac"
description: "How EnviousWispr 2.6.3 handles Apple Screen Sharing, Parallels, UTM, Citrix, Windows App, and RustDesk so your dictated text lands inside remote sessions."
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
    answer: "Different remote apps and guest systems use different paste shortcuts (Ctrl+V for Windows or Linux, Cmd+V for Mac) and require clipboard sharing inside the remote session. Defaulting to Off (copy only) avoids sending the wrong keystroke while still placing your dictation on the Mac clipboard."
  - question: "Do I need to turn on Remote desktop paste for Apple Screen Sharing?"
    answer: "No. With Paste dictations automatically on, Apple Screen Sharing receives Cmd+V automatically whenever EnviousWispr confirms Edit > Use Shared Clipboard is checked and the shared screen has focus, regardless of your Remote desktop paste setting."
  - question: "Why does my dictated text stay on my Mac clipboard after pasting into a VM?"
    answer: "Remote desktop tools need the text available on your Mac clipboard for the guest session, and leaving it there also lets you paste again inside the remote window until your next copy or dictation."
  - question: "Can I use Paste Last Dictation or History inside a remote desktop window?"
    answer: "Yes. Click inside the remote screen first, then trigger Paste Last Dictation (Control+Command+V or the menu bar) or choose Paste from History. Both follow your Remote desktop paste setting or Apple Screen Sharing Shared Clipboard check, even if automatic paste is off."
---

Dictating into a Windows session over Citrix, a Linux virtual machine in UTM, or another Mac over Screen Sharing has always hit a wall: macOS Accessibility cannot inspect a remote desktop's pixels as a native text field, and sending `Cmd+V` into a Windows or Linux window does nothing useful. **EnviousWispr** is a free, open-source (**GPLv3**) dictation app for Apple Silicon Macs (macOS 14 Sonoma or later, plus a separate Android app), and version 2.6.3 adds dedicated handling for remote desktops and virtual machines.

Before dictating, keep macOS **Accessibility** permission allowed for EnviousWispr, leave **Paste dictations automatically** switched on under **Dictation Settings** > **Clipboard**, and click inside the remote screen where your cursor belongs.

## Apple Screen Sharing: automatic Cmd+V with Shared Clipboard

With **Apple Screen Sharing**, EnviousWispr checks whether your Mac clipboard is actually shared with the remote Mac before pasting.

1. Bring your Screen Sharing window to the front and open **Edit** in the Mac menu bar.
2. Make sure **Use Shared Clipboard** has a checkmark.
3. Click inside the remote Mac text field and dictate as usual.

When EnviousWispr confirms that **Use Shared Clipboard** is on and the shared screen still has focus, it automatically sends **Cmd+V** to the remote session regardless of what **Remote desktop paste** is set to.

If **Use Shared Clipboard** is off, EnviousWispr copies your dictation to your clipboard and shows **"Copied. Turn on Shared Clipboard in Screen Sharing"**. If it cannot read the menu state, it copies your text and shows **"Copied. Couldn't check Shared Clipboard in Screen Sharing"** so you can turn on Shared Clipboard and paste yourself.

## Parallels, UTM, Citrix, Windows App, and RustDesk

EnviousWispr recognizes third-party remote desktop and virtual machine clients, including **Parallels**, **UTM**, **Citrix**, **Windows App**, and **RustDesk** (as well as VMware Fusion, VirtualBox, TeamViewer, AnyDesk, RealVNC, Jump Desktop, Splashtop, Parsec, and Omnissa Horizon).

Out of the box, **Remote desktop paste** starts on **`Off (copy only)`**:

- Inside a recognized remote screen, EnviousWispr copies your dictation to your Mac clipboard without pressing a paste shortcut.
- Once per launch, when automatic paste is on, a quiet tip card (**Copied for \<App\>** or **Copied for remote desktop**) can appear with **Open Settings** and **Don't show again** so you know the option exists.
- Inside the app's own native Mac text boxes (such as a connection name field in a launcher window), EnviousWispr still pastes normally.

To turn on experimental automatic paste into a guest OS:

1. Open **Dictation Settings** > **Clipboard** and locate **Remote desktop paste**.
2. Choose **`Ctrl+V (Windows / Linux)`** for Windows or Linux sessions, or **`Cmd+V (Mac)`** for Mac guests.
3. Confirm clipboard sharing is enabled inside the remote app or guest system itself (for example, installing SPICE guest tools in a Linux VM under UTM, enabling clipboard sharing in Parallels or VMware, or allowing clipboard redirection in Citrix, Windows App, or RustDesk).

Always click inside the active remote screen before speaking, because an empty connection window in some clients can look like a remote screen. If a particular remote app drops the paste shortcut, paste manually inside the window or switch **Remote desktop paste** back to **`Off (copy only)`**.

## Your clipboard stays populated, and History still works

Normally, EnviousWispr saves and restores your clipboard around each paste. For a recognized remote screen, EnviousWispr **leaves your dictation on the Mac clipboard** after copying or sending the paste shortcut so the remote session can read it and you can paste again until your next copy or your next dictation.

You can also re-send earlier text straight into a remote session. Click inside the remote window first, then either use **Paste Last Dictation** (`Control+Command+V` or from the menu bar) or open **History** and pick `···` > **Paste**. Both commands follow your current **Remote desktop paste** choice (or **Use Shared Clipboard** in Apple Screen Sharing) even when **Paste dictations automatically** is off, as long as Accessibility permission is granted.

Read the complete setup and troubleshooting notes in [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/), see how normal Mac apps keep your clipboard intact in [Clipboard Preservation](/help/clipboard-preservation/), or check [Paste Not Working](/help/paste-not-working/) if permissions need a reset.
