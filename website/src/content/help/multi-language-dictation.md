---
title: "Multi-Language Dictation"
description: "Dictating in languages other than English."
category: "speech-engines"
section: "Transcription"
order: 2
keywords: ["language", "languages", "spanish", "french", "german", "hindi", "not english", "foreign language", "bilingual", "multilingual", "change language", "accent", "british english", "british spelling", "uk english", "english uk", "colour", "organise", "american spelling", "wrong language", "greek letters", "cyrillic", "lock language", "greek", "final sigma", "translate", "translation", "record and translate", "translate into", "dictate in one language"]
related: ["choosing-a-speech-engine-parakeet-vs-whisperkit", "filler-word-removal", "live-preview-words-on-screen"]
updated: 2026-12-15
deflection: "can_resolve"
---
EnviousWispr handles dozens of languages. The **Fast** engine (Parakeet) recognizes 25 European languages without needing you to pick one first. For other languages, switch to the **All Languages** engine (Whisper), which supports 99+.

### Lock or auto-detect my language

Under **Dictation Settings** > **Engine**, you can lock one language or leave **Auto-detect language** on. Both engines offer this. This is the language you speak. The language of EnviousWispr's own menus is a separate setting: see [the app's language](/help/sounds-and-appearance/).

- **On Fast (Parakeet)**, locking a language narrows the text to your own alphabet. A German dictation stops coming back with stray Greek or Cyrillic characters. A lock cannot tell apart two languages that share an alphabet, so it will not separate German from Dutch.
- **On All Languages (Whisper)**, locking a language is more accurate than auto-detect.
- **Dictating in Greek?** Choose **All Languages** under **Dictation Settings** > **Engine**. The Fast engine leaves the final ς off Greek words, such as "κύριο" for "κύριος".

To lock a language, switch off **Auto-detect language**, then click **Change** and pick your language. On All Languages, the language section appears once its model has finished downloading.

### Dictate in a language Fast does not cover

If your language is not one of the 25 the Fast engine covers, switch to All Languages.

1. **Open the engine settings.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and go to **Dictation Settings** > **Engine**.
2. **Select All Languages.** Click **Change**, then the **All Languages** card. If its model is not set up yet, click **Set up model**.
3. **Choose your language.** Switch off **Auto-detect language**, then click **Change** and pick your language. You can also leave auto-detect on.

Your next dictation should come back in the language you spoke.

### Write English with British spelling

Both engines write English with American spelling, so "organisation" comes out as "organization". Choose **English (UK)** to get British spelling instead: colour, centre, organise, travelled, favourite. It applies to dictation and to Transcribe a File, with AI Polish on or off.

1. **Turn off auto-detect.** Go to **Dictation Settings** > **Engine** and switch off **Auto-detect language**.
2. **Choose English (UK).** Click **Change** and pick **English (UK)**, directly under **English**. Its line reads "British spelling: colour, organise, centre".

Your next dictation says "colour" where it used to say "color".

What to expect:

- **It works with AI Polish on or off.** The spelling is changed before AI Polish runs and checked again after it, which catches American spelling that AI Polish puts back.
- **Words whose spelling depends on meaning are left as you said them.** "Program", "check", "practice", "license", "meter", "story" and "tire" each have a British spelling in only some of their meanings, so the app does not guess.
- **Names and your own words are kept.** A name in the middle of a sentence, such as "Kennedy Center", and anything in your custom words stays as written. A name at the very start of a sentence or list item can still be changed.
- **It changes spelling, not vocabulary.** "Apartment" stays "apartment". Your accent does not matter, and the engine still listens for English.
- **Auto-detect keeps American spelling.** The app converts to British spelling only while **English (UK)** is chosen.
- **Live Preview shows British spelling too.** With the Apple preview engine, Live Preview uses the English (United Kingdom) language pack. You may need to download it on the **Live Preview** page first.

### Mix languages, translate, and other limits

- **Keep to one language per sentence.** Auto-detect handles one language at a time and struggles when you switch languages in the middle of a sentence.
- **Translation has its own key.** AI Polish cleans up grammar and filler words in the transcript's own language. With your normal record key, a French transcript is meant to stay in French. To translate, use **Record and translate**, described below.

### Translate a dictation into another language

**Record and translate** is an optional keybind that translates one dictation into the language you choose, from 100 languages. Only this key translates. Your normal record key never does.

- **Choose a cloud model.** In **Settings** > **AI Polish**, select a Claude, OpenAI or Gemini model, or a supported Ollama cloud model. Until the selected model can translate, the **Record and translate** row shows only a note that links to **AI Polish**, and the key does nothing.
- **Set the key.** In **Settings** > **Keybinds** > **Recording**, set the keys you want in the **Record and translate** field. It has no key until you set one.
- **Pick the language.** Next to **Translate into**, click **Change** and pick a language from the searchable list. It starts on English, or on the language you picked for translation in an earlier version.
- **Dictate.** The key starts and stops recording the same way as your **Recording mode**. The translation follows your usual paste and clipboard settings.

What to expect:

- **Very short dictations are not translated.** They stay in the language you spoke.
- **Your text is kept if translation fails.** If the translation fails or takes too long, you get your text in the language you spoke, and a notice says "Couldn’t translate. Your original-language text was kept."
- **Names may change script.** The AI is told to copy names exactly, but a name that is not in **Your Words** may come back transliterated, for example written in another alphabet. Add names you use often to **Your Words** so the AI gets your preferred spelling.

### Filler words in other languages

The step that removes "um" and "uh" reads the language you are dictating in. It leaves some words alone because they are real words in that language:

- "er" stays in German, Dutch, Danish, Norwegian, Icelandic and Swedish.
- "um" stays in German, Portuguese, Slovenian, Croatian and Icelandic.

See [Filler Word Removal](/help/filler-word-removal/).

### Live Preview shows another language

The words shown in the pill while you speak come from a separate engine, but share your dictation language choice. Changing the language on the **Live Preview** page also changes it for dictation. With Auto-detect, Apple preview uses your Mac's language, while Universal detects the preview language itself. Some languages need a language pack from macOS or the Universal engine. See [Live Preview](/help/live-preview-words-on-screen/).
