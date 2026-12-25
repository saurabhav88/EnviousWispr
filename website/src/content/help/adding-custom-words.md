---
title: "Adding Custom Words"
description: "Teach EnviousWispr the exact spelling of names and specialised words it keeps getting wrong."
category: "custom-words"
section: "Dictionary"
order: 1
keywords: ["custom words", "vocabulary", "add a word", "my name", "names", "jargon", "technical terms", "spells my name wrong", "dictionary", "teach it a word", "acronyms", "how do I add a name", "where is your words", "fix a misspelled name", "turn on vocabulary packs", "import my contacts", "wrong spelling", "word keeps coming out wrong", "custom word not working", "Enable Dictionary"]
related: ["self-learning-dictionary", "why-is-my-dictation-inaccurate", "how-custom-word-correction-works", "using-snippets"]
updated: 2026-12-25
deflection: "can_resolve"
---
When EnviousWispr keeps misspelling a name or a specialised word, add it to your words to help it use your spelling. You often do not need to add it by hand: fix the word once in text EnviousWispr recently pasted, and the [Self-Learning Dictionary](/help/self-learning-dictionary/) adds it for you.

### Add a word it keeps getting wrong

1. **Open your words.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, then go to **Dictionary** > **Your Words**.
2. **Add the word.** Click **Add word**, type the exact spelling you want to appear, then click **Save**.

To see these steps played in the app, open **Dictionary** > **Help** and choose **Add a word yourself**.

EnviousWispr then looks for matching mishearings and applies your spelling. For example, adding "ChatGPT" helps it correct "Chat G P T". If it still misses your word, add the exact wrong version as a mishearing; a custom word cannot catch every recognition mistake.

If a word you added still comes out wrong, see [How Custom Word Correction Works](/help/how-custom-word-correction-works/). To make one word match more or fewer slips, change its **Match strictness**, explained in [How Match Strictness Works in Your Dictionary](/blog/how-match-strictness-works-in-your-dictionary/).

### Which words to add

A short, well-chosen list saves the most editing. These pay off most:

- Names of people you write to regularly.
- Your company name and your internal product names.
- Technical words, acronyms and jargon from your field that a general dictionary misses.

### Add a block of text instead of a word

A custom word is a spelling. If you want a whole block of text, such as your email address, a sign-off, or a link you send every week, use a snippet instead. See [Using Snippets](/help/using-snippets/).

### Add a ready-made pack of words

Vocabulary packs group common words by field, so you do not have to type each one.

1. **Open Vocabulary Packs.** Go to **Dictionary** > **Vocabulary Packs**.
2. **Switch on the packs you need.** Turn on the packs that match your work: Tech, Medical, Legal, Brands, and Names. Once switched on, each pack starts catching its known mishearings on your next dictation.

### Add names from your Contacts

You can pull names from the macOS Contacts app, so the people you write to are spelled correctly from your first dictation.

1. **Open Contacts import.** Go to **Dictionary** > **Contacts**.
2. **Import your contacts.** Click **Import** (or **Re-scan** if you imported before) on the **Import from Contacts** row. macOS asks for your permission the first time. Review the preview, then click **Add 1 name** or **Add N names** to add them, or **Done** if there are no new names to import. The row keeps an imported count pill beside the button.
3. **Choose whether to sync at launch.** Switch on **Keep in sync on launch** if you want EnviousWispr to check for new contacts each time it starts. This is off until you turn it on.

### Let EnviousWispr guess how a word gets misheard

When you add a word, EnviousWispr can work out how the speech engine is likely to mishear it and watch for those versions too. Adding "Kubernetes" prompts it to watch for versions like "Cooper net ease", so you do not have to think up the wrong spellings yourself.

This needs macOS 26 or later with Apple Intelligence switched on, and it all happens on your Mac. Without Apple Intelligence, your custom words still work as they should.

### My custom words stopped working

Automatic dictionary corrections run only while **Enable Dictionary** is on. It is the switch in **Dictionary** > **Your Words** > **Enable Dictionary**. Turn it on and your words apply again. If AI Polish uses a cloud provider (OpenAI, Gemini, or Claude) or an Ollama model other than EG-1 and S1-mini, eligible spellings you added can still be included in the polish prompt while dictionary corrections are paused.

### Do my words reach AI Polish?

While **Enable Dictionary** is on, your spellings are applied to your transcribed text before AI Polish runs, whether or not polish is switched on.

If you use a cloud provider for AI Polish (OpenAI, Gemini, or Claude), eligible custom words can be included in the cloud polish request with your text, so its rewrite keeps your spellings. For Ollama models (except EG-1 and S1-mini), downloaded models receive eligible custom words locally on your Mac, while hosted Ollama models receive them remotely on Ollama's servers.

When using Whisper, if the app cannot tell with confidence which language you spoke, it keeps the list back for that dictation. Apple Intelligence, EG-1 and S1-mini are never sent the word list. While **Enable Dictionary** is on, your words have already been applied to the text before AI Polish gets it, so nothing is lost.

### Move your words to another Mac

To back up your words, carry them to another Mac, edit them in a spreadsheet, or bring them in from another app, see [Importing and Exporting Custom Words](/help/importing-and-exporting-custom-words/).
