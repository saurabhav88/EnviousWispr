---
title: "Self-Learning Dictionary"
description: "Teach EnviousWispr a spelling by correcting a misheard word in the text it pasted. Learn how to undo a change or remove a word later."
category: "custom-words"
section: "Dictionary"
order: 5
keywords: ["self-learning dictionary", "learn from my edits", "learn from edits", "undo", "auto-learned", "correction", "misheard word", "custom words", "on-device", "local classifier", "word check", "Envious Word Check", "checked by", "learn-only", "privacy", "which apps", "VS Code", "Cursor", "code editor", "Screen Reader Optimized", "word not learned", "remove a learned word", "turn off learning", "wrong word added to dictionary", "learned again", "fixed the same word twice", "blocked", "stop learning a word", "forget learning memory", "look-alike", "different misspelling", "misheard differently"]
related: ["adding-custom-words", "how-custom-word-correction-works", "adding-a-word-from-your-selection", "privacy-overview", "model-downloads-and-management"]
updated: 2026-12-25
deflection: "can_resolve"
---
When a check on your Mac agrees your edit was a correction, the word joins **Your Words** with the mishearing attached, without opening Settings.

### Teach it a word by fixing it

1. **Dictate and paste as usual.** Nothing changes about recording.
2. **Fix the word.** Say you dictated "send it to Saoirse" and it came out "send it to Sasha". Click into the pasted text and change "Sasha" to "Saoirse".
3. **Read the pill.** The pill shows **Saoirse** above **Added to dictionary**. If the word was already in Your Words or a vocabulary pack, it shows **Updated in dictionary** because the new mishearing was added to that entry. Your change is already saved.

There is nothing else to answer, now or later.

### Undo a word it learned

The pill gives you 12 seconds to click **Undo**. Move your pointer over the pill to pause the countdown. When you move it away, you have at least 2 seconds left. Click **×** to close the pill and keep the change.

Click **Undo** to remove a newly learned word or restore an updated entry. For a new word, the confirmation normally names it, for example **“Saoirse” removed**. For an updated entry, it says **Undone**. If you let the countdown finish, the change stays.

If the pill says **Couldn’t undo**, open **Dictionary** > **Your Words** and check the entry. Delete a word you did not want to add. For a word you already had, edit the entry and remove the new sound-alike to keep the rest.

Undo also tells EnviousWispr you did not want that fix. After one Undo, the same fix can still be learned again, so you can try the feature as often as you like.

EnviousWispr can block a fix after you say no to it twice. While the block stays, EnviousWispr does not learn that misspelling as that word. A different misspelling fixed to the same word can still be learned (see [A word I fixed wasn’t learned](#a-word-i-fixed-wasnt-learned)). Deleting a learned word, or removing a sound-alike it learned, can count as one of those two "no"s. To remove one block or clear them all, see [Forget what it remembers](#forget-what-it-remembers).

### Remove a word it learned

1. **Open Your Words.** Go to **Dictionary** > **Your Words**.
2. **Filter for learned words.** Choose the **Auto-learned** filter to see words the Self-Learning Dictionary added, or words it attached a sound-alike to. They carry a small sparkle, and so does each sound-alike it attached to a word you added yourself.
3. **Edit or delete what you need.** Change or remove them the way you would any other word.

Deleting a learned word, or removing a sound-alike it learned and saving, counts like one Undo for each fix it learned. The second "no" for the same fix blocks it.

### A word I fixed wasn't learned

Not every edit becomes a dictionary entry. The feature is meant for fixing misheard words, not for rewriting a sentence, changing your mind about a word or fixing punctuation.

Before it saves a word, EnviousWispr can ask a small correction model on your Mac to look at the dictation and your edit. The model answers one question: is the new word what you actually said, spelled the way you want it? If the model says no, the word is not saved from that edit, but EnviousWispr can remember the fix.

If the correction model says no to a fix after you clearly finished editing, EnviousWispr can remember that fix. If you make the same fix again in a later dictation, and the new word looks like a name, brand or term (it has a capital letter that is not only there because a sentence starts, as in "CENIT" or "TeamViewer", or it mixes letters and digits, as in "Tele2"), it can be learned without asking the model again.

The same goes for a different misspelling of the same word. Say the correction model said no when you changed "Vesperize" to "WisprEyes", or EnviousWispr remembered an Undo for that fix. If a later dictation comes out "Visparize" and you change it to "WisprEyes" too, the two misspellings look alike, so "WisprEyes" can be learned without asking the model.

This also works when the earlier fix is blocked. The earlier fix must come from an earlier dictation: two fixes in the same dictation do not count. Both misspellings must use Latin letters, look alike and be no longer than 40 characters. A pair such as "he" and "him" does not count. In each dictation, EnviousWispr looks for an earlier look-alike for at most two fixes, even when it finds none. Other fixes can still go to the correction model as usual.

A new word made only of lowercase letters, such as "got" to "received", never takes either shortcut, however often you make the fix.

If your edit was a real correction and nothing was learned, check these:

- **You blocked that fix.** After you say "no" to a fix twice (with Undo, or by deleting the learned word), EnviousWispr can block it. While the block stays, EnviousWispr does not learn that misspelling as that word. Remove it from the **Blocked words** list to let it be learned again. See [Forget what it remembers](#forget-what-it-remembers).

- **The pill said Couldn’t save.** EnviousWispr could not confirm that the correction was saved, so check **Your Words** before you try again. This can happen when the mishearing already belongs to another word as a trigger, the word it was about had been deleted in the meantime, or the dictionary file could not be updated. This pill stays for 3 seconds.
- **The app does not share its text.** Some apps and custom web editors never share their text with macOS accessibility. The dictation still pastes normally, but nothing is learned. In VS Code, Cursor and other editors built on VS Code, turn on [Screen Reader Optimized mode](#code-editors).
- **The watch ended early.** EnviousWispr stops watching if you clear the text box, click into a different text box, dictate again, rewrite the text instead of fixing a word, or switch to another app before the watch begins. After two pauses in your editing, it also stops judging further fixes to that paste.
- **You stopped without moving on.** If the only sign you were done was a pause or a switch to another app, the correction model has to be surer before it saves the word, because a half-typed word looks the same. Moving the cursor off the word right after your fix counts as done. Dictating again within a minute and before you leave that app does too, and so does sending the text in most apps (when sending clears or closes the text box): the usual check then applies.
- **The text went to the clipboard.** EnviousWispr only follows text it pasted itself.
- **You want the word now.** Add it yourself in **Dictionary** > **Your Words**. See [Adding custom words](/help/adding-custom-words/).
- **The correction model is not ready.** Open **Dictionary** > **Self-Learning**. The **Learn new words** line shows a short status word: **Ready**, **Off**, **Not ready** or **Not available**. When you need to act, for example to start, cancel or retry the download, the line keeps its button. Other reasons are inside the **?** next to the title. EnviousWispr normally starts the download after first-run setup is complete and your speech model is ready. The model is about 320 MB (the download line in the app shows it as 305 MB). It runs on your Mac's own chip and answers in a fraction of a second.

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

A learned word never replaces text on its own. When a later dictation contains a mishearing you corrected before, EnviousWispr asks a word check on your Mac one question about that spot: in this sentence, did you mean the learned word? Only the spots it approves change. That is how it swaps an ordinary word for your term where you meant the term, for example "Twist" to "Tuist", and leaves the ordinary word alone in a sentence where you meant it. A mishearing it has not seen yet is usually left alone until you correct it once.

With **Enable Dictionary** on and a word check available, a learned phrase can also match known mishearings of another learned word inside it. For example, a username correction containing your first name plus initials can use the mishearings already learned for your first name.

The word check decides which offered corrections to apply. When there are more spots than it checks in one dictation, it checks the earliest ones, and a longer match goes first at the same place. With **Enable Dictionary** or **Fix words it learned** off, learned corrections are not applied.

If learned words are not being applied, check these:

- **Enable Dictionary is off.** Learning goes on while **Learn new words** is on and ready, but learned fixes are paused. On the **Self-Learning** tab, **Fix words it learned** says **Paused** if that switch is on. Switch on **Enable Dictionary** in **Dictionary** > **Your Words**, or use the button in the note at the top of the tab. That button is **Enable Dictionary** on **Self-Learning**, or **Turn on** on **Vocabulary Packs** or **Contacts**.
- **Fix words it learned is off.** **Learn new words** can still save corrections while it is on and ready, and hard swaps still work while **Enable Dictionary** is on, but learned corrections pause, including spellings you saved as **Self-Learning** in Quick Add. Switch on **Fix words it learned** in **Dictionary** > **Self-Learning**.
- **Fix words it learned is not Ready.** Look at **Fix words it learned** in **Dictionary** > **Self-Learning**. It says **Ready** when a word check is in use; click the **?** to see which one, for example **Available with Envious Word Check**. While the check is downloading, or if it could not download or is not ready, it says **Not ready**, or **Not available** when your polish choice cannot check learned words. If **Learn new words** is on and ready, EnviousWispr keeps saving corrections, and they start fixing dictations once the check is ready. When a download failed or Envious Word Check could not load, a **Try again** button appears if the app can retry.
- **The check ran out of time.** If the word check cannot answer in time, your text arrives exactly as it would have without it. That costs at most about two and a half seconds for a dictation. For Transcribe a File, each part of a long file can wait up to about 1.2 seconds more, and a little more when a part is in a different language. A very short dictation after a quiet stretch may reach the check while it is still loading, and is then left as it would be without the check.

The word check works in every dictation language, for dictation and for Transcribe a File.

### Which word check is used

The check depends on the polish choice you use:

| Polish choice | Word check |
|---|---|
| EG-1, EG-1 Mini or EG-1 Micro | That size's own word check |
| S1-mini | S1-mini's own word check |
| Apple Intelligence, a cloud provider, Ollama, or no polish | Envious Word Check |

The word check is a separate download from the correction model: about 500 MB for Envious Word Check, 122 MB for EG-1's, 63 MB for EG-1 Mini's, 41 MB for EG-1 Micro's and 81 MB for S1-mini's. Envious Word Check downloads only while **Enable Dictionary** is on and a polish choice you use for dictation or Transcribe a File needs it.

It loads into memory only when something needs it: a dictation, a file you start in Transcribe a File (**Start transcription** or **Clean it again**), a recording EnviousWispr recovered after an unexpected quit or a cancel with [Escape Recovery](/help/escape-recovery/), or when you press **Try again**. Starting EnviousWispr or changing a setting does not load it.

Finishing its download loads it only if a dictation, a file transcription or a recording recovery already running needs it. It normally leaves memory after about 10 minutes without use. Work still using it can keep it longer, and turning off **Enable Dictionary** or choosing polish options with their own word check can release it sooner.

### Does it send anything off my Mac?

The watching and the judging run on your Mac and send nothing off it. Envious Labs never receives the text EnviousWispr watches, the word you fixed, or the mishearing it attached. Your voice never leaves your Mac either: transcription happens on it.

What Envious Labs can receive is metadata with no content in it:

- **Only while Share usage metrics is on** (in **App Settings** > **Privacy**): why a watch was skipped or how it ended, how long it lasted, a broad kind of app (native, web-based, browser or other), counts about the edit and how the watch lost the text (never the text itself), which correction check it tried, whether the check answered or why it did not, how many fixes it was asked about and accepted and how long it took, whether the edit ended clearly (you moved the cursor away, sent the text or dictated again) or only by a pause or a switch to another app, whether a word was saved (and if not, which of three fixed reasons), whether the saved word was new, existing or from a pack, whether it was learned by the correction model, from a repeated fix or from a look-alike fix, whether Undo was shown or pressed and whether it restored the previous dictionary state, whether an Undo, a deleted learned word or a removed sound-alike was remembered as a "no" and which of those it was (and whether that blocked the fix), and how often a blocked fix was skipped. Word-check reports can include which check ran, whether it could answer and why not, and counts and timing. They do not include the words it checked. Some of these reports carry the same anonymous ID as that dictation's own usage report, which includes the identifier of the app you pasted into. See [What data is collected](/help/what-data-is-collected/). Also only while this switch is on, the app can send one memory report per launch after at least 12 minutes without dictation, file transcription or other work that uses the speech engine. It reports the main app's memory use, time since launch and whether Envious Word Check is loaded and needed. If a speech model is loaded, it reports the model's name and any available revision and variant.
- **Error reports, controlled by Send crash reports** (in **App Settings** > **Privacy**): if the correction model fails to load, returns a broken answer or cannot be asked, the app can send one error report per kind per launch. The report includes the kind of error, a fixed cause code, the correction check involved and your macOS major version, and may include the model's version. It does not include dictated or watched text, or the original error message.

Every word check runs locally, including when you use cloud polish. The word check itself sends no text over the network. If you choose cloud polish, the selected text goes directly to your chosen provider under your own account, never through Envious Labs, after any learned-word corrections have been applied on your Mac. Custom words you added yourself may also go to that provider with the selected text.

### Forget what it remembers

EnviousWispr keeps a small memory on your Mac of the fixes the correction model said no to and the fixes you said no to. It stays on your Mac, next to your dictionary, and is never sent anywhere. A fix that is not blocked is forgotten after 90 days without being seen again. A blocked fix stays blocked until you clear it.

1. **Open Self-Learning.** Go to **Dictionary** > **Self-Learning**.
2. **Open Blocked words.** When the memory holds something, a **Learning memory** row shows how many fixes are blocked, for example **2 blocked**. Click it to open the **Blocked words** window.
3. **Find the fix.** Each blocked fix shows what was heard and the word it was fixed to. Type in **Search blocked words** to find one.
4. **Unblock one fix.** Click **Unblock** beside a fix to let it be learned again. While the window is open, **Undo** puts back the last one you unblocked.
5. **Clear everything if needed.** Click **Reset learning memory…**, then confirm with **Reset memory**. Blocked words may be learned again.

**Unblock** and **Reset learning memory…** change only this memory. Words already in Your Words stay there. If it says **Couldn’t reset. Try again.**, some of the memory may not have been cleared; try again.

### Turn off learning from my edits

1. **Open Self-Learning.** Go to **Dictionary** > **Self-Learning**.
2. **Switch off learning.** Turn off **Learn new words**. Click the **?** beside it for a short description and a **Learn more** link to this page.

Turning it off stops new learning only. Words it already learned stay in Your Words and keep fixing dictations through the word check until you remove them, or turn off **Fix words it learned** or **Enable Dictionary**. The **Auto-learned** filter finds them all.

### Does it work on my Mac?

The correction model is approved for every macOS that EnviousWispr supports, macOS 14 through macOS 27, so the Self-Learning Dictionary runs on any Apple silicon Mac. If a future macOS has not been examined yet, the **Learn new words** line says **Not available**, and its **?** says **Not available on this version of macOS yet**. Your choice is kept and applies as soon as your Mac qualifies.
