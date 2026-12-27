---
title: "Multi-Language Dictation"
description: "Dictating in languages other than English."
category: "speech-engines"
section: "Transcription"
order: 2
keywords: ["language", "languages", "spanish", "french", "german", "hindi", "not english", "foreign language", "bilingual", "multilingual", "change language", "accent", "british english", "british spelling", "uk english", "english uk", "colour", "organise", "american spelling", "wrong language", "greek letters", "cyrillic", "lock language", "greek", "final sigma", "translate", "translation", "record and translate", "translate into", "dictate in one language", "japanese", "chinese", "korean", "arabic", "vietnamese", "cohere", "needs another model", "spoken language", "automatic"]
related: ["choosing-a-speech-engine-parakeet-vs-whisperkit", "filler-word-removal", "live-preview-words-on-screen"]
updated: 2026-12-27
deflection: "can_resolve"
---
Which languages you can dictate in depends on your speech model. **Parakeet Ultra** knows 25 European languages. **Cohere Large** and **Cohere Small** know 14: Arabic, Chinese, Dutch, English, French, German, Greek, Italian, Japanese, Korean, Polish, Portuguese, Spanish and Vietnamese. **Whisper** knows 99+. [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/) compares them.

### Set my language or leave it on Automatic

Under **Dictation Settings** > **Engine**, the **Spoken language** row sets the language you speak. Every model has it. It shows **Automatic** when no language is set. The language of EnviousWispr's own menus is a separate setting: see [the app's language](/help/sounds-and-appearance/).

- **On Parakeet Ultra**, setting a language narrows the text to your own alphabet. A German dictation stops coming back with stray Greek or Cyrillic characters. It cannot tell apart two languages that share an alphabet, so it will not separate German from Dutch.
- **On Whisper**, set your language if **Automatic** guesses it wrong. A set language skips the guessing step.
- **On Cohere Large and Cohere Small**, setting a language tells the model which of its 14 languages to write. On **Automatic**, no language is set and the model decides. Speech outside its 14 languages often comes out as wrong text. The row reminds you: **Cohere supports 14 languages. Check yours here.**
- **Dictating in Greek?** Use Cohere Large, Cohere Small or Whisper. Parakeet Ultra leaves the final ς off Greek words, such as "κύριο" for "κύριος".

To set a language, click the button on the **Spoken language** row and choose your language in the **Dictation language** window. To switch back to automatic detection, pick the first row, **Auto-detect language**. With a Cohere model, that row is called **Automatic** and reads **Cohere supports 14 languages. Others may be transcribed incorrectly.**

### Dictate in a language my model does not know

The **Dictation language** window lists the languages your model knows under **WORKS WITH** and the model's name. Languages it does not know are under **NEEDS ANOTHER MODEL**. With Whisper, the list is under **ALL LANGUAGES**.

To see which languages a model supports before choosing it, open the model list and click its number of languages or the **?** beside it. Checking the list does not select or download the model.

1. **Open the language list.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, go to **Dictation Settings** > **Engine**, and click the button on the **Spoken language** row.
2. **Pick your language.** Choose it under **NEEDS ANOTHER MODEL**. A box opens. If a model that knows it is on your Mac, the box names that model. If none is, it names the models that know it.
3. **Switch models.** Click **Use** with the model's name if the box offers it. Otherwise click **See models** and click **Download & use** beside a model that knows your language. When it is ready, go back to **Spoken language** and choose your language.

Your next dictation should come back in the language you spoke.

### Write English with British spelling

The speech models usually write English with American spelling, so "organisation" comes out as "organization". Choose **English (UK)** to get British spelling instead: colour, centre, organise, travelled, favourite. It works with AI Polish on or off. Transcribe a File has its own setting: on its **Set up** step, click **Change** beside **Language** and choose **English (UK)**.

1. **Open the language list.** Go to **Dictation Settings** > **Engine** and click the button on the **Spoken language** row.
2. **Choose English (UK).** Pick **English (UK)**, directly under **English**. Its line reads "British spelling: colour, organise, centre".

Your next dictation says "colour" where it used to say "color".

What to expect:

- **It works with AI Polish on or off.** The spelling is changed before AI Polish runs and checked again after it, which catches American spelling that AI Polish puts back.
- **Words whose spelling depends on meaning are left as you said them.** "Program", "check", "practice", "license", "meter", "story" and "tire" each have a British spelling in only some of their meanings, so the app does not guess.
- **Names and your own words are kept.** A name in the middle of a sentence, such as "Kennedy Center", and anything in your custom words stays as written. A name at the very start of a sentence or list item can still be changed.
- **It changes spelling, not vocabulary.** "Apartment" stays "apartment". Your accent does not matter, and the speech model still listens for English.
- **Automatic keeps American spelling.** The app converts to British spelling only while **English (UK)** is chosen.
- **Live Preview shows British spelling too.** With the Apple preview engine, Live Preview uses the English (United Kingdom) language pack. You may need to download it on the **Live Preview** page first.

### Mix languages, translate, and other limits

- **Keep to one language per sentence.** **Automatic** handles one language at a time and struggles when you switch languages in the middle of a sentence.
- **Translation has its own key.** AI Polish cleans up grammar and filler words in the transcript's own language. With your normal record key, a French transcript is meant to stay in French. To translate, use **Record and translate**, described below.

### Translate a dictation into another language

**Record and translate** is an optional keybind that translates one dictation into the language you choose, from 100 languages. Only this key translates. Your normal record key never does.

1. **Choose a cloud model.** In **AI Polish**, select a Claude, OpenAI or Gemini model, or a supported Ollama cloud model. Until the selected model can translate, the **Record and translate** row shows only a note that links to **AI Polish**, and the key does nothing.
2. **Set the key.** In **Keybinds** > **Recording**, set the keys you want in the **Record and translate** field. It has no key until you set one.
3. **Pick the language.** Next to **Translate into**, click **Change** and pick a language from the searchable list. It starts on English, or on the language you picked for translation in an earlier version.
4. **Dictate.** The key starts and stops recording the same way as your **Recording mode**. The translation follows your usual paste and clipboard settings and lands in the target language.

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
