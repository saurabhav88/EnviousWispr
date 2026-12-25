---
title: "How Text Gets Pasted Into Your App"
description: "How your dictation reaches the app you were typing in, and which apps work."
category: "pasting-your-text"
section: "Paste System"
order: 1
keywords: ["paste", "how does it type", "where does the text go", "delivery", "spacing", "capitals", "capitalisation", "capitalization", "stop capitalising", "stop capitalizing", "capital letters", "extra space", "no space", "jams words together", "smart insertion", "middle of a sentence", "cursor", "wrong window", "address bar", "trailing space", "web address"]
related: ["clipboard-preservation", "paste-not-working", "using-snippets"]
updated: 2026-12-25
deflection: "can_resolve"
---
EnviousWispr targets the original app, window and text box you were typing in when you started recording. It works in most places you can type, including native Mac apps, web browsers, and apps built on web technology such as VS Code, Slack, Discord and Notion.

### My text went to the window I started in

EnviousWispr captures your active app, window and text box when you begin recording, not when you finish. If capturing the text box fails at the start, EnviousWispr can retry looking it up inside that original app (and confirm it belongs to the original window when one was captured) when delivery begins. That anchoring aims to deliver your words to the original app, window and text box even when the app has several windows open, such as two browser windows, as long as that target stays open and available until delivery runs.

If that window is closed by the time your text is ready, EnviousWispr does not paste into another window. Unless a newer clipboard write suppressed the copy fallback, it leaves your words on the clipboard and shows the **Copied. Press ⌘V to paste** notice.

### How EnviousWispr delivers the text

EnviousWispr chooses a delivery method based on what the target app supports and whether it can bring the right window forward:

| Delivery method | When EnviousWispr uses it | Effect on your clipboard |
| :--- | :--- | :--- |
| **Write directly into the text box** | When the target app supports a verifiable direct text insertion. | Does not touch your clipboard at all. |
| **Paste with Cmd+V or Edit > Paste** | When direct insertion is unavailable or unsuited to the editor. | Saves and restores your clipboard if **Restore clipboard after paste** is on. |
| **Paste with a macOS script** | When the target app cannot be brought forward for a normal paste. | May trigger a macOS Automation permission prompt; see [Granting Permissions](/help/granting-permissions-microphone-accessibility-and-automation/). |
| **Copy to clipboard with notice** | When Accessibility is off or automatic pasting is blocked or missed. | Copies your dictation for manual Cmd+V pasting unless you wrote something newer to the clipboard during delivery. |

If a missed paste cannot be detected automatically, use [Paste Last Dictation](/help/paste-not-working/#get-my-last-dictation-back) or **History** to retrieve your words. If your text does not show up, see [Paste Not Working?](/help/paste-not-working/).

### Space and capital letters around your cursor

**Smart insertion** looks at the text on either side of your cursor and adjusts your dictation to match it. When you dictate into the middle of a sentence in a language that uses word spaces, it adds a space where one is needed and adjusts the leading capital letter so your new words do not jam against existing text or start mid-sentence with a capital.

**Smart insertion** is on by default. To switch it off, open **Dictation Settings** > **Clipboard** and turn off **Smart insertion**.

Capital matching works in English, German, French, Italian, Spanish, Portuguese, Dutch, Danish, Swedish, Finnish, Russian and Turkish. German follows its own grammar rules, so nouns keep their capital letters. In other languages that use word spaces, EnviousWispr adjusts spacing and leaves your capital letters as spoken, while scripts that do not separate words with spaces keep their own spacing conventions.

### Dictating a snippet

A dictation that expands a snippet skips **Smart insertion** spacing and capital changes. The text you saved arrives word for word, with any date, time or clipboard placeholders filled in and only the usual trailing space after it. See [Using Snippets](/help/using-snippets/).

### Dictating a web address into the address bar

With **Smart insertion** on, dictating into the address bar of Safari, Chrome, Brave or Edge omits the trailing space you would otherwise have to delete. In Chrome and Brave, pressing Return right after dictating a web address navigates directly to it.

If you switch **Smart insertion** off, trailing-space suppression for address bars stops applying.

### Will dictating erase what I copied?

Usually not. Direct text insertion leaves your clipboard untouched. When EnviousWispr uses clipboard-based pasting and **Restore clipboard after paste** is on (the default), it saves what was on your clipboard before pasting and puts it back right after pasting, unless you copied something newer during delivery. See [Clipboard Preservation](/help/clipboard-preservation/).

### Permission needed to insert text

EnviousWispr needs the macOS Accessibility permission to insert text into other apps. Without Accessibility, EnviousWispr copies your text to your clipboard (unless a newer clipboard write suppressed the copy fallback) and shows either **Auto-paste needs Accessibility** with a **Grant** button or **Copied. Press ⌘V to paste**.

Paste manually with Cmd+V when the app confirms a copy; if there is no copy confirmation, use **Copy last dictation** or **History** to retrieve your text. Full-screen games and other apps that block simulated typing also prevent automatic insertion. See [Accessibility Permission Not Working](/help/accessibility-permission-not-working/).
