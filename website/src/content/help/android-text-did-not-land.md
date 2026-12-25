---
title: "Text Did Not Appear on Android"
description: "Where your words went when they did not land in the app, and how to get them back from the clipboard or History."
category: "android"
section: "Fixing Problems on Android"
order: 4
keywords: ["android text not appearing", "android paste not working", "words did not land", "copied press and hold paste", "saved in history android", "password field android", "android clipboard", "auto-copy to clipboard"]
related: ["android-accessibility-access", "android-bubble-not-showing", "android-starting-a-dictation"]
updated: 2026-12-25
deflection: "never_intervene"
---
When finished text does not land in your app, EnviousWispr shows a short message telling you whether your words are on the clipboard or saved in **History**. Whether fallback copies go to the clipboard or **History** depends on Accessibility access and your **Auto-copy to clipboard** setting.

### Read the message

| Message | Where your words are | What to do |
|---|---|---|
| **Copied. Press and hold, then tap Paste.** | On the clipboard | Press and hold in the text box, then tap **Paste** |
| **Copied too, if it did not arrive. Press and hold, then tap Paste.** | On the clipboard, and may already be in the text box | Check the box before you paste |
| **Saved in History. Open EnviousWispr to copy.** | In **History** | Open the app and tap **Copy** or **Insert** |
| **Saved in History too, if it did not arrive.** | In **History**, and may already be in the text box | Check the box before inserting or copying |
| **Kept on this phone. Open EnviousWispr to find them.** | On your phone | Open the app and look in **History** |
| **Saving your words. Open EnviousWispr to check.** | Being saved on your phone | Open the app and check **History** |
| **Your words could not be saved. Please dictate again.** | Not saved | Dictate again |

If the message ends with **Auto-paste is off; turn it back on in Accessibility settings.**, EnviousWispr could not insert directly because auto-paste switched off. See [Accessibility Access on Android](/help/android-accessibility-access/).

### Get your words from History

1. **Open History.** Open EnviousWispr and tap the **History** tab.
2. **Reuse the dictation.** Tap the card to expand it, then tap **Copy** to put the text on your clipboard or tap **Insert** to retry placing it into the text field.

You know it worked when **Copied** appears or your text lands in the field.

### Why it happens

- **Accessibility access is off or disconnected.** Without Accessibility access, EnviousWispr cannot insert into other apps. Words go to the clipboard if **Auto-copy to clipboard** is on, or to **History** if it is off.
- **It was a password or PIN field.** EnviousWispr never types into password or PIN fields. The message tells you where your words went instead.
- **You started outside a text box.** Starting from the Quick Settings tile, the in-app microphone button, or the side button outside an editor cannot target a text box, so finished words go to the clipboard or **History**.

### Control clipboard and insertion behavior

Open the navigation drawer and tap **Clipboard** to adjust how EnviousWispr handles pasting:

- **Auto-copy to clipboard.** Keeps finished text ready on the clipboard when direct insertion is unavailable.
- **Restore clipboard after paste.** Restores what was previously on your clipboard after automatic insertion finishes.
- **Smart insertion.** Matches spacing and capitalization to the text around your cursor.

Changes under **Clipboard** take effect on your next recording, so editing them never alters a dictation already in progress.
