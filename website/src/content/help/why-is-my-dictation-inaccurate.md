---
title: "Why Is My Dictation Inaccurate?"
description: "The checks worth running when your dictation comes out wrong."
category: "troubleshooting"
section: "Transcription Issues"
order: 2
keywords: ["inaccurate", "wrong words", "typos", "bad accuracy", "not accurate", "gets my words wrong", "misheard", "poor quality", "garbled", "names spelled wrong", "improve accuracy", "wrong language", "words changed", "rewrote my text"]
related: ["adding-custom-words", "choosing-your-microphone"]
updated: 2026-12-27
deflection: "show_but_always_send"
---
Dictation gets less accurate when the audio is weak, the wrong microphone is in use, the language setting does not match your speech, or the speech engine meets an unfamiliar word. Start with the fix that matches what you see.

### The words are wrong, or the phrasing changed

First find out which half went wrong. Open **History** and click **Show edits** (when available) to compare **Original** and **Polished**, or read the dictation back if AI polish was off.

- **The words themselves are wrong.** That points at the audio, the language setting or the speech engine. Check the microphone, your language setting and your custom words.
- **The words in Original are right, but the phrasing changed in Polished.** AI Polish rewrote your text. Go to **AI Polish**, switch **Enable AI Polish** off, and dictate again to confirm.
- **A name in your pasted text differs from what History shows.** **Use what’s on screen** can spell names the way your window shows them, and it can sometimes pick a similar name by mistake. History keeps the text from before the paste, without that change from your screen. To stop this, switch **Use what’s on screen** off under **Dictation Settings** > **Clipboard**.

### Get closer to the microphone

Weak audio lowers accuracy. Try a headset microphone, or move nearer to your Mac. Dictate the same sentence both ways and compare the results in **History**. Speak at your normal pace: slowing down or over-enunciating makes recognition worse.

### It is using the wrong microphone

1. **Open the microphone settings.** Open EnviousWispr and go to **Dictation Settings** > **Microphone**.
2. **Pick your device.** The **Input device** list starts on **Auto**, which follows the input device your Mac is set to and can use another available microphone if that input is unsuitable. That may not be the one you are speaking into. Pick your microphone from the list. The picker then shows its name in place of **Auto**.

### The same name or word comes out wrong every time

Names, companies and specialised words from your field are not in a general speech model. Teach them to EnviousWispr.

1. **Add the words.** Open **Dictionary** > **Your Words** and add them. Each word appears in the list once you have added it.
2. **Switch on vocabulary packs.** Open **Vocabulary Packs** and switch on the packs that match your work.

This is the fix for a colleague's name that is spelled wrong every single time. See [Adding Custom Words](/help/adding-custom-words/).

### My language comes out wrong

Each speech model knows a different set of languages:

| Speech model | Languages supported | Spoken language setting |
|---|---|---|
| **Parakeet Ultra** | 25 European languages | Choose your language or **Automatic** |
| **Cohere Large** | 14 languages | Choose your language or **Automatic** |
| **Cohere Small** | 14 languages | Choose your language or **Automatic** |
| **Whisper** | 99+ languages | Set a specific language if **Automatic** guesses wrong |

If your current model does not know your language, switch models:

1. **Open Speech model settings.** Go to **Dictation Settings** > **Engine** and click **Change** under **SPEECH MODEL** (or **Choose** if the card says **No model in use**).
2. **Choose a matching model.** Pick a model that knows your language.
3. **Set your spoken language.** Set your language on the **Spoken language** row. On Whisper, picking a specific language skips the guessing step when **Automatic** guesses wrong.

See [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/) and [Multi-Language Dictation](/help/multi-language-dictation/).

### Faster Transcription is making mistakes

If you switched **Faster Transcription** on, switch it back off under **Dictation Settings** > **Engine**. On Parakeet Ultra, it roughly doubled the number of wrong words in our tests. See [Faster Transcription](/help/live-transcription-streaming-asr/).
