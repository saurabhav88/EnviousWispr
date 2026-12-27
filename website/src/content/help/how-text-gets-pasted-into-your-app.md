---
title: "How Text Gets Pasted Into Your App"
description: "How your dictation reaches the app you were typing in, and which apps work."
category: "pasting-your-text"
section: "Paste System"
order: 1
keywords: ["paste", "how does it type", "where does the text go", "delivery", "spacing", "capitals", "capitalisation", "capitalization", "stop capitalising", "stop capitalizing", "capital letters", "extra space", "no space", "jams words together", "smart insertion", "middle of a sentence", "cursor", "wrong window", "address bar", "trailing space", "web address", "use what's on screen", "screen awareness", "apps to skip", "email layout", "sign-off", "name spelled wrong", "file names", "code names", "camelCase"]
related: ["clipboard-preservation", "paste-not-working", "using-snippets"]
updated: 2026-12-27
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

### Use what's on screen: emails, names, file names and code names

**Use what's on screen** lets EnviousWispr read the window you are dictating into so it can lay out an email and match the spelling on your screen. It is on by default.

| What it does | Example | Works in |
| :--- | :--- | :--- |
| **Email layout** puts your greeting and sign-off on their own lines. | Dictating an email message that starts with a greeting. | Supported mail apps and web mail such as Gmail in a browser. English, German, French and Spanish. |
| **Names** of people, companies and products match the spelling in your window, including a last name after a title or greeting. | "Hi Kerov" becomes "Hi Kairav" when Kairav is on screen. | English. |
| **File names** you say with their ending match how they appear on your screen. | "settings dot json" becomes `settings.json`. | Any app that shares its text. English. |
| **Code names** of two or more spoken words match how they appear in your code. | "max retry count" becomes `maxRetryCount`. | Code editors, terminals such as Terminal and iTerm2, and the Claude, Codex and Antigravity apps. English, macOS 15 or later. |

**What it needs.** AI Polish must be on. When AI Polish is off, EnviousWispr does not read your screen for this. Email layout and spelling fixes also need automatic paste (**Paste dictations automatically**) and the macOS Accessibility permission. Dictations that expand a snippet do not get email layout or spelling fixes from your screen.

**Turn it on or off.** Open **Dictation Settings** > **Clipboard** and use the **Use what's on screen** switch.

**Skip an app.** With the switch on, find **Apps to skip** below it, click **Add app** and choose the app. Click **Remove** beside an app to take it off the list.

**Always skipped.** EnviousWispr skips password boxes it recognizes, known password apps, recognized remote desktop and virtual machine apps, and EnviousWispr itself. It also skips the screen whenever macOS has secure keyboard entry on.

**What it cannot do.**

- It does not always work. When EnviousWispr is unsure, your words stay as you said them.
- It can sometimes pick the wrong name if a similar-sounding one is visible on screen. Check names before you send.
- Some apps do not share their text, and some do not say who a message goes to.
- On macOS 14, fewer names are fixed, and code names are not available.
- **History** saves your text before pasting, so it does not show spelling or layout changes from your screen.

**Saved names.** A word saved in your Dictionary takes priority over a name on screen. With **Learn new words** on, EnviousWispr can save a misspelled name that your screen corrected and show **Added to dictionary** with **Undo**. Until you undo it, a saved name can also replace another person's name that sounds the same. See [Self-Learning Dictionary](/help/self-learning-dictionary/).

**VS Code.** You may need to set `editor.accessibilitySupport` to `on` in VS Code before EnviousWispr can read code in an editor tab.

Nothing EnviousWispr reads is sent to Envious Labs, and it takes no pictures of your screen. See [What Data Is Collected](/help/what-data-is-collected/#what-stays-on-my-mac).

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
