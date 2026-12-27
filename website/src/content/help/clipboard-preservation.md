---
title: "Clipboard Preservation"
description: "How EnviousWispr avoids trampling what you already had copied."
category: "pasting-your-text"
section: "Paste System"
order: 2
keywords: ["clipboard", "copied text", "lost what i copied", "overwrites clipboard", "restore clipboard", "cmd v", "pasteboard", "dictation replaced my clipboard", "clipboard history", "auto-copy"]
related: ["how-text-gets-pasted-into-your-app", "adding-a-word-from-your-selection"]
updated: 2026-12-27
deflection: "can_resolve"
---
Dictating does not overwrite what you already copied in the normal case. Direct text insertion leaves your clipboard untouched. When EnviousWispr uses clipboard-based pasting, **Restore clipboard after paste** (on by default) saves what is on your clipboard right before pasting, then puts it back after pasting unless you copied something newer during delivery.

The saved clipboard is not limited to plain text: rich text, files and images are preserved as well.

### When EnviousWispr leaves your clipboard alone

In three situations EnviousWispr skips restoring your previous clipboard, each to avoid losing data:

- **Direct text insertion succeeded:** EnviousWispr wrote directly into the text box and never touched your clipboard at all.
- **Another app updated your clipboard during delivery:** A copy already on your clipboard when delivery takes its snapshot can be temporarily replaced during paste or overwritten by a later copy fallback. Only if you or a clipboard manager makes a newer copy during delivery (while snapshot capture, pasting, or fallback is running) does EnviousWispr leave that newer content untouched and suppress the copy fallback.
- **A paste failed or fell back to copy:** Unless a newer clipboard write suppressed it, EnviousWispr leaves the finished dictation on your clipboard so you can paste it yourself with Cmd+V.

### Keep my dictation on the clipboard

To control whether EnviousWispr pastes automatically or leaves dictations on your clipboard, open **Dictation Settings** > **Clipboard**. Of the four clipboard preservation switches below, all except the last are on by default:

| Setting | Default | What it does |
| :--- | :--- | :--- |
| **Paste dictations automatically** | On | Switch off to copy each dictation to your clipboard instead of pasting automatically. Turning this off replaces your previous clipboard, even if **Restore clipboard after paste** is on. |
| **Auto-copy to clipboard** | On | Copies your dictation to your clipboard whenever automatic pasting is skipped (locked on while **Paste dictations automatically** is off). |
| **Restore clipboard after paste** | On | Saves and restores your clipboard after clipboard-based pasting. Switch off to keep clipboard-based dictations on your clipboard for pasting again elsewhere (direct text insertion still leaves your clipboard alone). |
| **Hide dictations from clipboard manager apps** | Off | Marks temporary clipboard writes so supported clipboard history apps skip them (requires **Restore clipboard after paste** to be on). |

When both **Restore clipboard after paste** and **Hide dictations from clipboard manager apps** are on, even a dictation placed on the clipboard because **Paste dictations automatically** is off carries the hide marker for clipboard manager apps that respect it. A dictation left on the clipboard because a paste failed is not marked.

**Dictation Settings** > **Clipboard** also includes **Remote desktop paste**, **Smart insertion** (which matches spacing and capitals around your cursor), and **Use what's on screen** (which lays out emails and spells names as your screen shows them). See [How Text Gets Pasted Into Your App](/help/how-text-gets-pasted-into-your-app/).

### Will my clipboard history app save my dictation?

By default, a clipboard manager app such as Raycast, Maccy, Paste, Pastebot, Clipy or Flycut may record dictations whenever EnviousWispr pastes through the clipboard. Direct insertion into a text box never uses the clipboard and leaves no entry in clipboard history.

To keep temporary paste traffic out of clipboard history, open **Dictation Settings** > **Clipboard** and turn on **Hide dictations from clipboard manager apps**. EnviousWispr marks both the temporary dictation and the restored clipboard with the standard "do not record" marker.

- **Apps that skip marked writes:** Raycast, Maccy, Paste, Pastebot, Clipy and Flycut follow that marker and skip saving them.
- **Apps that still record:** Other tools, such as Alfred, may still save clipboard entries regardless of the marker.
- **Limits:** This switch requires **Restore clipboard after paste** to be on, and if a paste fails and EnviousWispr leaves the dictation on your clipboard for manual pasting, clipboard managers can still save it. Your Mac clipboard, Cmd+C and Cmd+V continue to work normally.

### Quick Add and your clipboard

Adding a word from a selection normally reads your highlighted text without touching your clipboard. Some apps, such as iPad-style messaging apps and certain terminals, do not expose selected text directly. In those apps, EnviousWispr briefly copies your selection, reads it, and restores your previous clipboard, which causes both entries to appear in clipboard history.

The switch for this fallback is **Read selections through the clipboard**, under **Quick Add** on **Dictation Settings** > **Clipboard**. It is on by default, and it automatically stays off inside recognized remote desktop and virtual machine apps. See [Adding a Word From Your Selection](/help/adding-a-word-from-your-selection/).
