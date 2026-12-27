---
title: "Self-Learning Dictionary"
description: "Teach EnviousWispr a spelling by correcting a misheard word in the text it pasted. Learn how to undo a change or remove a word later."
category: "custom-words"
section: "Dictionary"
order: 5
keywords: ["self-learning dictionary", "learn from my edits", "learn from edits", "undo", "auto-learned", "correction", "misheard word", "custom words", "on-device", "local classifier", "word check", "learn-only", "no download", "added to dictionary", "name from my screen", "email address", "not available", "privacy", "which apps", "VS Code", "Cursor", "code editor", "Screen Reader Optimized", "word not learned", "remove a learned word", "turn off learning", "wrong word added to dictionary", "learned again", "fixed the same word twice", "blocked", "stop learning a word", "forget learning memory", "look-alike", "different misspelling", "misheard differently"]
related: ["adding-custom-words", "how-custom-word-correction-works", "adding-a-word-from-your-selection", "privacy-overview", "model-downloads-and-management"]
updated: 2026-12-27
deflection: "can_resolve"
---
When a check on your Mac agrees your edit was a correction, the word joins **Your Words** with the mishearing attached, without opening Settings.

### Teach it a word by fixing it

1. **Dictate and paste as usual.** Nothing changes about recording.
2. **Fix the word.** Say you dictated "send it to Saoirse" and it came out "send it to Sasha". Click into the pasted text and change "Sasha" to "Saoirse".
3. **Read the pill.** The pill shows **Saoirse** above **Added to dictionary**. If the word was already in Your Words or a vocabulary pack, it shows **Updated in dictionary** because the new mishearing was added to that entry. Your change is already saved. If you start another dictation right away, the pill can appear after that dictation. A newer correction can take its place.

There is nothing else to answer, now or later.

### Names spelled from your screen

With [AI polish](/help/ai-polish-and-cloud-data/) on, **Use what’s on screen** can spell a misheard person, company or product name the way your window shows it. This feature works in English. When **Learn new words** is also on, EnviousWispr can save that name to Your Words and show **Added to dictionary** with **Undo**. The saved name then works like any other learned word, even when it is no longer on your screen.

- **Not every fixed name is saved.** Only a broken spelling qualifies, so if the heard word is an ordinary word or a common first name, it is not saved. At most one name is saved per dictation, and none while an earlier **Undo** is still waiting or on screen. The text also has to be pasted into the app.
- **One Undo is enough.** For a name saved from your screen, the first **Undo** blocks that fix. EnviousWispr does not save it again and stops changing that misheard word to that name, even while your window shows the name.
- **Watch for sound-alikes.** A saved name can also replace another person’s name that sounds the same. If that happens, click **Undo** or delete the word in **Your Words**.
- **Your own edits are not watched for that paste.** When a dictation uses any spelling from your screen, EnviousWispr does not learn from edits you make to that pasted text.

To turn off screen reading, open **Dictation Settings** > **Clipboard** and turn off **Use what’s on screen**.

### Email addresses you fix

Speech engines can get an email address slightly wrong. When Self-Learning is on and you fix the address by hand once, EnviousWispr can remember it and write the right address next time you say it. The misheard address must be close to the right one, not a different address. This helps with a dot or an initial you do not say, such as in "j.smith", because EnviousWispr cannot hear it. Keep **Enable Dictionary** and **Fix words it learned** on so the saved address is applied.

### Undo a word it learned

The pill gives you 12 seconds to click **Undo**. Move your pointer over the pill to pause the countdown. When you move it away, you have at least 2 seconds left. Click **×** to close the pill and keep the change.

Click **Undo** to remove a newly learned word or restore an updated entry. For a new word, the confirmation normally names it, for example **“Saoirse” removed**. For an updated entry, it says **Undone**. If you let the countdown finish, the change stays.

If the pill says **Couldn’t undo**, open **Dictionary** > **Your Words** and check the entry. Delete a word you did not want to add. For a word you already had, edit the entry and remove the new sound-alike to keep the rest.

Undo also tells EnviousWispr you did not want that fix. After one Undo, a fix you typed yourself can still be learned again, so you can try the feature as often as you like. A [name saved from your screen](#names-spelled-from-your-screen) is blocked on the first Undo.

EnviousWispr can block a fix after you say no to it twice. While the block stays, EnviousWispr does not learn that misspelling as that word. A different misspelling fixed to the same word can still be learned (see [A word I fixed wasn’t learned](#a-word-i-fixed-wasnt-learned)). Deleting a learned word, or removing a sound-alike it learned, can count as one of those two "no"s. To remove one block or clear them all, see [Forget what it remembers](#forget-what-it-remembers).

### Remove a word it learned

1. **Open Your Words.** Go to **Dictionary** > **Your Words**.
2. **Filter for learned words.** Choose the **Auto-learned** filter to see words the Self-Learning Dictionary added, or words it attached a sound-alike to. They carry a small sparkle, and so does each sound-alike it attached to a word you added yourself.
3. **Edit or delete what you need.** Change or remove them the way you would any other word.

Deleting a learned word, or removing a sound-alike it learned and saving, counts as one Undo for each learned fix. The second "no" for the same fix blocks it. Deleting a name saved from your screen counts as one "no", so use **Undo** on the pill if you want to stop it right away.

### A word I fixed wasn't learned

Not every edit becomes a dictionary entry. The feature is meant for fixing misheard words, not for rewriting a sentence, changing your mind about a word or fixing punctuation.

Before it saves a word, EnviousWispr can ask the dictionary model on your Mac to look at the dictation and your edit. The model answers one question: is the new word what you actually said, spelled the way you want it? If the model says no, the word is not saved from that edit, but EnviousWispr can remember the fix.

If the model says no to a fix after you clearly finish editing, EnviousWispr can still remember it. If you make the same fix again in a later dictation, EnviousWispr can learn it without asking the model again, as long as the new word looks like a name, brand or term. That means it has a capital letter that is not only from starting a sentence, such as "CENIT" or "TeamViewer", or it mixes letters and digits, such as "Tele2".

The same goes for a different misspelling of the same word. Say the model said no when you changed "Vesperize" to "WisprEyes", or EnviousWispr remembered an Undo for that fix. If a later dictation comes out as "Visparize" and you change it to "WisprEyes" too, the two misspellings look alike, so "WisprEyes" can be learned without asking the model.

This also works when the earlier fix is blocked. The earlier fix must come from a previous dictation: two fixes in the same dictation do not count. Both misspellings must use Latin letters, look alike and be no longer than 40 characters. A pair such as "he" and "him" does not count. In each dictation, EnviousWispr checks at most two fixes for an earlier look-alike, even when it finds none. Other fixes can still go to the model as usual.

A new word made only of lowercase letters, such as "got" to "received", never takes either shortcut, however often you make the fix.

If your edit was a real correction and nothing was learned, check these:

- **You blocked that fix.** EnviousWispr can block a fix after you say "no" to it twice (with Undo or by deleting the learned word), or once for a name saved from your screen. While the block is in place, EnviousWispr does not learn that misspelling as that word. Remove it from the **Blocked words** list to let it be learned again. See [Forget what it remembers](#forget-what-it-remembers).

- **The pill said Couldn’t save.** EnviousWispr could not confirm that the correction was saved, so check **Your Words** before you try again. This can happen when the mishearing already belongs to another word as a trigger, the word it was about had been deleted in the meantime, or the dictionary file could not be updated. This pill stays for 3 seconds.
- **The app does not share its text.** Some apps and custom web editors never share their text with macOS accessibility. The dictation still pastes normally, but nothing is learned. In VS Code, Cursor and other editors built on VS Code, turn on [Screen Reader Optimized mode](#code-editors).
- **The watch ended early.** EnviousWispr stops watching if you clear the text box, click into a different text box, dictate again, rewrite the text instead of fixing a word, or switch to another app before the watch begins. After two pauses in your editing, it also stops judging further fixes to that paste.
- **The text took a spelling from your screen.** Edits to that paste are not watched. See [Names spelled from your screen](#names-spelled-from-your-screen).
- **You stopped without moving on.** If the only sign you finished was a pause or switching to another app, the model needs to be more certain before saving the word, because a half-typed word looks the same. Moving the cursor off the word right after your fix counts as done. Dictating again within a minute before leaving that app also counts, as does sending the text in most apps (when sending clears or closes the text box). In those cases, the usual check applies.
- **The text went to the clipboard.** EnviousWispr only follows text it pasted itself.
- **You want the word now.** Add it yourself in **Dictionary** > **Your Words**. See [Adding custom words](/help/adding-custom-words/).
- **Learn new words says Not available.** Open **Dictionary** > **Self-Learning**. The **Learn new words** line shows **Ready**, **Off** or **Not available**. **Not available** means the dictionary model could not load. Quit EnviousWispr and open it again. If it still says **Not available**, download the app again from [enviouswispr.com](https://enviouswispr.com) and replace the old copy.

### Which apps it works in

The Self-Learning Dictionary watches the pasted text for up to 60 seconds through macOS accessibility, the same channel a screen reader uses. It needs the Accessibility permission you already granted for automatic paste. Without it, nothing is watched. It works wherever the app shares its text box that way, which is most of them. The watch also ends early if the app stops sharing its text.

| Where you pasted | What happens |
|---|---|
| Native Mac apps (Mail, and any app whose text box works with a screen reader) | Watched. A fix inside the pasted text is judged. |
| Terminals (Ghostty and terminals that share their rows the same way) | Watched, including when the terminal wraps a long dictation onto several rows. |
| Apps built on web technology (WhatsApp is one) | Watched. EnviousWispr asks these apps to switch on accessibility first, then waits a moment for the pasted text to show up before it starts watching. |
| Code editors: VS Code and editors built on it, such as Cursor, Windsurf and Antigravity IDE | Watched only when the editor's **Screen Reader Optimized** mode is on. With it off, the editor does not share its text, so nothing is learned. See [Code editors](#code-editors). |
| Web pages in Safari, Chrome, Brave and Edge | Watched where the page's text box shares its text with accessibility, which most do. Some custom editors on web pages do not, and then there is nothing to watch. |
| Password fields | Never watched. |
| Text that went to the clipboard instead of being pasted | Not watched. |

### Code editors

VS Code and the editors built on it share the text in an editor tab with macOS accessibility only in their **Screen Reader Optimized** mode. Turn it on once to let the Self-Learning Dictionary see your fixes there:

1. **Open the command palette.** Press Cmd+Shift+P in the editor.
2. **Run the command.** Type **Toggle Screen Reader Accessibility Mode** and press Return.
3. **Check the status bar.** It now says **Screen Reader Optimized**. Running the same command again turns the mode off.

Dictation pastes into these editors the same way with the mode on or off.

### Learned words aren't fixing my dictations

A learned word never replaces text on its own. When a later dictation contains a mishearing you corrected before, EnviousWispr asks the dictionary model on your Mac one question about that spot: in this sentence, did you mean the learned word? Only the spots it approves change. That is how it swaps an ordinary word for your term when you meant the term, such as "Twist" to "Tuist", while leaving the ordinary word alone when you meant it. A mishearing it has not seen yet is usually left alone until you correct it once.

With **Enable Dictionary** on, a learned phrase can also match known mishearings of another learned word inside it. For example, a username correction containing your first name plus initials can use the mishearings already learned for your first name.

The model decides which suggested corrections to apply. It can still miss a spot or change a word you meant. If one dictation has more spots than the model checks, it checks the earliest ones first, and a longer match takes priority at the same spot. With **Enable Dictionary** or **Fix words it learned** off, learned corrections are not applied.

If learned words are not being applied, check these:

- **Enable Dictionary is off.** Learning continues while **Learn new words** is on, but learned fixes are paused. On the **Self-Learning** tab, **Fix words it learned** says **Paused** if that switch is on. Turn on **Enable Dictionary** in **Dictionary** > **Your Words**, or click the button in the note at the top of the tab: **Enable Dictionary** on **Self-Learning**, or **Turn on** on **Vocabulary Packs** or **Contacts**.
- **Fix words it learned is off.** **Learn new words** can still save corrections, and hard swaps still work while **Enable Dictionary** is on, but learned corrections are paused, including spellings you saved as **Self-Learning** in Quick Add. Turn on **Fix words it learned** in **Dictionary** > **Self-Learning**.
- **Fix words it learned says Not available.** The dictionary model could not load. Quit EnviousWispr and open it again.
- **The check ran out of time.** The model normally answers in a few milliseconds, but it may still be loading. If it has not answered after about 1.2 seconds, your text arrives as it would have without the check. For Transcribe a File, that limit applies to each section of a long file.

The check works with every AI polish option, including no polish, and in every dictation language. It runs for both dictation and Transcribe a File.

### One small model inside the app

The Self-Learning Dictionary needs no download. One small model is built into EnviousWispr to decide which words to learn and check learned words in later dictations. If an earlier version downloaded larger dictionary models, EnviousWispr deletes them after you update.

The model uses about 24 MB of memory. It loads when you start a recording and have a learned word to check, or the first time it is needed for a fix. It stays in memory until you quit, or until you turn off **Learn new words** along with either **Fix words it learned** or **Enable Dictionary**.

### Does it send anything off my Mac?

Watching for edits and running the dictionary model both happen on your Mac, and nothing is sent off it. Envious Labs never receives the text EnviousWispr watches, the word you fixed, the mishearing it attached, or your voice.

Metadata with no text content, such as counts, timing, and error status, is sent only when you leave **Share usage metrics** or **Send crash reports** on under **App Settings** > **Privacy**. For the full list of what is collected and how to turn those switches off, see [What Data Is Collected](/help/what-data-is-collected/#self-learning-dictionary) and [Privacy Overview](/help/privacy-overview/).

The dictionary model runs on your Mac, even when you use cloud polish, and sends no text over the network. If the model cannot load or cannot check a fix, an error report without any of your text is sent when **Send crash reports** is on. If you choose cloud polish, the selected text goes directly to your chosen provider under your own account, never through Envious Labs, after learned-word corrections are applied on your Mac. Custom words you added yourself may also go to that provider with the selected text. Learned words are not on that list, but the text can already contain them.

### Forget what it remembers

EnviousWispr keeps a small memory on your Mac of fixes that you or the model said no to. It stays on your Mac, next to your dictionary, and is never sent anywhere. A fix that is not blocked is forgotten after 90 days if it is not seen again. A blocked fix stays blocked until you clear it.

1. **Open Self-Learning.** Go to **Dictionary** > **Self-Learning**.
2. **Open Blocked words.** When the memory holds something, a **Learning memory** row shows how many fixes are blocked, for example **2 blocked**. Click it to open the **Blocked words** window.
3. **Find the fix.** Each blocked fix shows what was heard and the word it was fixed to. Type in **Search blocked words** to find one.
4. **Unblock one fix.** Click **Unblock** beside a fix to let it be learned again. While the window is open, **Undo** puts back the last one you unblocked.
5. **Clear everything if needed.** Click **Reset learning memory…**, then confirm with **Reset memory**. Blocked words may be learned again.

**Unblock** and **Reset learning memory…** change only this memory. Words already in Your Words stay there. If it says **Couldn’t reset. Try again.**, some of the memory may not have been cleared; try again.

### Turn off learning from my edits

1. **Open Self-Learning.** Go to **Dictionary** > **Self-Learning**.
2. **Switch off learning.** Turn off **Learn new words**. Click the **?** beside it for a short description and a **Learn more** link to this page.

Turning it off only stops new learning. Words it already learned stay in Your Words and keep fixing dictations until you remove them, or until you turn off **Fix words it learned** or **Enable Dictionary**. The **Auto-learned** filter finds them all.

### Does it work on my Mac?

The Self-Learning Dictionary comes with EnviousWispr, so it works on the same Macs: Apple Silicon running macOS 14 or later. If the model cannot load, **Learn new words** says **Not available**, and **Fix words it learned** can say **Not available**, **Off** or **Paused**.
