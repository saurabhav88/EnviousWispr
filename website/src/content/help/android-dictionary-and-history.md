---
title: "Dictionary and History on Android"
description: "Teach EnviousWispr for Android your names and terms, enable Self-Learning Dictionary, use Quick Add and Snippets, import or export words, and reuse past dictations in History."
category: "android"
section: "Using EnviousWispr on Android"
order: 10
keywords: ["android dictionary", "custom words android", "self-learning dictionary android", "quick add android", "snippets android", "aliases android", "import words android", "export words android", "android history", "copy past dictation", "keep dictation"]
related: ["android-text-did-not-land", "android-privacy"]
updated: 2026-12-25
deflection: "never_intervene"
---
The **Dictionary** tab teaches EnviousWispr how to spell names and terms it might mishear, **Snippets** inserts saved text when you speak a trigger phrase, and the **History** tab stores completed dictations on your phone so you can copy or retry inserting them.

### Add a word manually

1. **Open Dictionary.** Tap the **Dictionary** tab, then tap **Add**.
2. **Type the spelling.** Under **Preferred spelling**, enter the word exactly as you want it written.
3. **Add aliases.** Under **What EnviousWispr might hear**, add common misspellings, nicknames, or sound-alike phrases.
4. **Choose strictness and save.** Pick **Loose**, **Default**, or **Strict** under **Match strictness**, then tap **Save**.

Your new word appears in the **Dictionary** list and applies to future dictations.

### Add a word from selected text

You can add a word while reading in another app without opening EnviousWispr first.

1. **Highlight the word.** Select the text you want to save in another app.
2. **Choose Quick Add.** Tap **Add to EnviousWispr** in Android's text-selection menu (when shown by that app or device).
3. **Confirm the spelling.** Adjust **Preferred spelling** in the **Add to Your Words** dialog if needed and tap **Add**.

You know it worked when a confirmation message says the word was added to **Your Words**.

### Turn on Self-Learning Dictionary

**Self-Learning Dictionary** watches for words you fix right after dictating and saves them automatically, marked with a sparkle (`✦`) in your **Dictionary** list with an **Undo** option when learned. It requires **Auto-paste** ([Accessibility access](/help/android-accessibility-access/)) and downloads about 360 to 410 MB over Wi-Fi (plus about 700 MB on your phone if you use **EG-1 Micro**).

1. **Open Dictionary settings.** On the **Dictionary** tab, tap the gear button beside **Export**.
2. **Turn learning on.** Tap **Turn on** beside **Self-Learning Dictionary**, read the consent notice, and tap **Turn on** to start downloading the learning files.
3. **Manage blocked fixes.** Under **Learning memory**, any fix you deleted or undid stays blocked so EnviousWispr will not learn it again. Tap **Allow** beside an entry to permit it again, or tap **Forget all** and tap **Forget** to confirm clearing the blocked list.

### Import or export your words

Tap **Import** on the **Dictionary** tab and choose one of three options:

| Import option | What it does |
|---|---|
| **Import from Contacts** | Previews distinctive names from your address book on your phone and saves them only after you tap **Add 1 name** or **Add [number] names**. |
| **Paste Words** | Paste an EnviousWispr vocabulary export or one spelling per line. |
| **Open a file** | Open a `.txt` word list or an EnviousWispr `.json` export (up to 2 MB). |

Tap **Export** to save your dictionary as `enviouswispr-words.txt`.

### Set up Snippets

**Snippets** lets you speak a **Command word** followed by a **Spoken trigger** to insert saved text such as an address or signature.

1. **Open Snippets.** Open the navigation drawer and tap **Snippets**.
2. **Check your command word.** Tap **Command word** to customize the single spoken word you say before any trigger.
3. **Add a snippet.** Tap **Add**, fill in **Spoken trigger** and **Text to insert**, optionally tap **Today's date** (`{{date}}`) or **Time now** (`{{time}}`) to insert the current date or time, and tap **Save**.

Note that snippets requiring the previous clipboard cannot read it on Android while you are dictating in another app.

### Find or reuse a past dictation

Open the **History** tab and type in **Search history** to filter past dictations. Tap any card to expand it and view the finished text, original spoken transcript, and microphone used.

- **Copy.** Copies the finished text to your clipboard and shows **Copied**.
- **Insert.** Retries inserting the text into your previous text field if an earlier paste did not land.
- **Keep.** Pins the dictation at the top of **History**.
- **Delete.** Removes the entry from **History**.

Recordings that produced no words, or dictations you cancelled, are not saved as completed entries. If EnviousWispr closed in the middle of a recording, **History** can display that interrupted recording so you know words were lost.
