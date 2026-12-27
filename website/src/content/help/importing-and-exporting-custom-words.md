---
title: "Importing and Exporting Custom Words"
description: "Move your custom words to another Mac, or bring them in from another dictation app."
category: "custom-words"
section: "Dictionary"
order: 3
keywords: ["import", "export", "backup my words", "csv", "move to a new mac", "transfer", "share my word list", "switch from another dictation app", "bring my words over", "delete several words", "remove many words"]
related: ["adding-custom-words", "using-snippets"]
updated: 2026-12-27
deflection: "can_resolve"
---
Your custom words are the names and specialised words you have taught EnviousWispr. You can back them up, move them to another Mac, or bring them in from another dictation app. Every control on this page is under **Dictionary** > **Your Words**.

### Bring in words from a file, a list or another app

Importing adds new words to your list without changing the words you already have.

1. **Open the import tool.** Click **Import** on the **Your Words** tab.
2. **Choose your source.** Choose **Paste words** to paste a list of words, **Open a file** for a saved file, or **From another app** to import from another dictation app. A file can be a previous export from EnviousWispr, a spreadsheet saved as CSV, or a plain-text `.txt`, `.text`, `.md` or `.list` file with one word per line. Save plain-text lists and CSV files as UTF-8.
3. **Review the list.** Check the words it found.
4. **Add them.** Click **Add N words** (or **Add 1 word** for one entry) to confirm, and the words join your list. If every word is already in your dictionary, the review button says **Add nothing**. Imported words are ordinary custom words and behave like any others.

### Import words from another dictation app

EnviousWispr can read your vocabulary from Wispr Flow, FluidVoice, Superwhisper, Vox, TypeWhisper, Spokenly, Juno, or Handy, if they are installed on your Mac. Click **Import** under **Dictionary** > **Your Words**, choose **From another app**, and pick it.

It brings over the words you added yourself, along with any misspellings that app was already correcting for you. A few apps store more than a word list, and only the word list comes across:

- **Handy** keeps a separate list of filler words it removes from your dictation. Those are not brought across, because you asked Handy to remove them, not keep them. Its prompts and tuning settings stay behind too. You do not need to quit Handy first.
- **Juno** ships with around 400 built-in words. Only the words you added are imported, so your list stays yours.
- **Spokenly** can store find-and-replace rules written as patterns rather than plain words. Those are skipped, because a pattern is not a word.
- **TypeWhisper** entries you have switched off are not imported at all. For the entries that are, its case-sensitivity setting for each word comes across. Its match-strictness setting does not.
- **Wispr Flow** text shortcuts are skipped, because they are text expansions rather than vocabulary. EnviousWispr's version of those is [Snippets](/help/using-snippets/), and you can import them from Wispr Flow separately under **Snippets**.

If an app holds entries but none of them can come across, EnviousWispr tells you how many it found rather than saying it found nothing.

### Does importing read another app's files?

Only after you pick that app in the import screen. EnviousWispr does not look inside another app's files in the background. It reads them on your Mac, and Envious Labs never receives your words. The other app's files are only read, never changed, and you review every word before anything is added.

If you use a cloud provider for AI Polish (OpenAI, Gemini, or Claude), eligible custom words can be included in the cloud polish request with your text, whether or not you imported them. With Ollama (other than EG-1 and S1-mini), downloaded models receive eligible custom words locally on your Mac, while hosted Ollama models receive them remotely. See [Adding Custom Words](/help/adding-custom-words/).

### Back up your words or move them to a new Mac

Exporting creates a file holding your whole custom word list.

1. **Start the export.** On the **Your Words** tab, click **Export**.
2. **Choose the format.** Next to **File format:**, choose **Complete copy for another Mac (.json)** to keep the exported words' settings and learning dates, or **Spreadsheet to edit (.csv)** to work on your words in Numbers or Excel.
3. **Save the file.** Choose where on your Mac to store it, then click **Export**.

Use the complete copy to move to a new Mac or keep a backup. The backup EnviousWispr offers before you delete several words is always the complete copy.

To use the file on another Mac, install EnviousWispr there, open **Dictionary** > **Your Words**, click **Import**, and open the file you saved.

### Edit your words in a spreadsheet

Export with **Spreadsheet to edit (.csv)**, add rows in Numbers or Excel, save the file as CSV in UTF-8 (in Excel, choose the CSV UTF-8 format), then import it with **Import** > **Open a file**. Words you already have are left as they are, so import adds only the new rows. To change a word you already have, edit it on **Your Words**.

Each row is one word. If two rows list the same word, their spellings are combined, and spellings that differ only in capitalization are both kept. These are the columns:

| Column | What it holds |
| --- | --- |
| **word** | The word as you want it written. This is the only column you need. |
| **aliases** | Other spellings of the word, separated by semicolons, such as `k8s;kube`. EnviousWispr can use these spellings to replace matching text with the word. Spellings listed under **self_learning** need a word check before they can be replaced. If **self_learning_word** is `true`, that check applies to every spelling in the row. |
| **self_learning** | Spellings EnviousWispr checks in the sentence before changing them, separated by semicolons. A spelling listed only here is added to the word too. |
| **self_learning_word** | `true` when EnviousWispr learned the whole word from your edits, so every spelling of it is checked in the sentence. |
| **category** | `general`, `person`, `brand`, `acronym` or `domain`. |
| **case_sensitive** and **force_replace** | `true` or `false`. |
| **priority** | A whole number. |
| **strictness** | `loose`, `standard`, `strict`, or a number from `0` to `1`. |

Leave a cell empty to keep the usual setting. A spreadsheet with only a **word** column is a plain list of words. You can add a **note**, **notes**, **comment** or **comments** column for your own notes; EnviousWispr ignores it.

EnviousWispr checks the first row that is not blank for column names. A row with one cell is a header only if it says `word` or `term` in lowercase. A row with several cells is a header if at least one cell names a known column. An unknown column name in a header can stop the import with a message naming that column, so a column of spellings is not skipped by mistake.

To put a semicolon inside a spelling, write `\;`. To put a backslash inside a spelling, type the backslash twice.

**Lists made for other dictation apps also import.** In a file with a **word** column and a **replacement** column, **replacement** is the right word and **word** is the misheard spelling, which becomes its alias. A row with an empty **replacement** is a plain word. If your list has two columns and no first row naming them, with the misheard spelling first, add the line `word,replacement` at the top (or `word;replacement` for a semicolon-separated file). If the first line is `sep=,` or `sep=;`, put that line directly below it.

**Things to know:**

- Use a first row naming the columns if any row has a value in a second or later column. Empty cells at the end of a row are fine. In a one-column list, a first line of `word` or `term`, in lowercase, is read as the column name (spaces around it are ignored). Any other first line, such as `Word`, is imported as a word.
- A file that uses semicolons between columns also imports, as long as its first row names the columns.
- When the file is not a valid CSV, or a value in **case_sensitive**, **force_replace**, **self_learning_word**, **priority** or **strictness** cannot be read, the import stops, says what to fix, and adds nothing. An unknown **category** uses the default category.
- Spellings learned from your edits stay learned through the spreadsheet. Only the complete copy (.json) keeps when each word was learned.

### Delete several words at once

You can select a group of words instead of deleting them one at a time.

1. **Turn on selection.** Click **Mass edit**, at the right end of the line of column names above your list of words.
2. **Choose the words.** Tick the box next to every word you want to remove.
3. **Delete them.** Click **Delete N…**, where N is how many words are ticked, then confirm with **Delete N words** (or **Delete 1 word** for one entry) to remove them.
