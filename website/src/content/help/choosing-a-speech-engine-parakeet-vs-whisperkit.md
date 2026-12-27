---
title: "Choosing a Speech Model"
description: "Which of the four speech models to use: Parakeet Ultra, Cohere Large, Cohere Small or Whisper, and how to switch."
category: "speech-engines"
section: "Transcription"
order: 1
keywords: ["parakeet", "parakeet ultra", "whisper", "whisperkit", "whisper large v3 turbo", "cohere", "cohere large", "cohere small", "speech model", "which model", "which engine", "engine", "speech engine", "model", "accuracy vs speed", "most accurate", "switch model", "switch engine", "transcription engine", "which is better", "fast engine", "all languages", "slower on this mac", "japanese", "chinese", "korean", "arabic", "vietnamese", "engine is slow", "wrong language", "does not know", "needs another model", "download whisper model", "download cohere"]
related: ["multi-language-dictation", "model-downloads-and-management", "why-is-my-dictation-inaccurate"]
updated: 2026-12-27
deflection: "can_resolve"
---
EnviousWispr has four speech models: **Parakeet Ultra**, **Cohere Large**, **Cohere Small** and **Whisper**. Pick the one that knows your language, then choose between speed, accuracy and size.

All four run on your Mac. None of them sends your audio anywhere, and none needs an internet connection once it is downloaded.

### Which speech model should I use?

| | Parakeet Ultra | Cohere Large | Cohere Small | Whisper |
| --- | --- | --- | --- | --- |
| The app calls it | Fastest | Most accurate | Smallest | Most languages |
| Languages | 25 European | 14 | 14 | 99+ |
| Download | 632 MB | 1.4 GB | 386 MB | 886 MB |
| Wait time | 0.2 s | 0.5 s | 0.3 s | 1.1 s, or 2.7 s on Automatic |

**Wait time** is how long the text took after 30 seconds of speech, measured on one M6 Mac mini with 16 GB of memory and AI Polish off. The model list in the app shows the same figures. Older Macs take longer.

- **Parakeet Ultra** is the quickest choice for the 25 European languages it knows.
- **Cohere Large** made the fewest mistakes of the four on our public English test recordings of conversation. On public recordings of read speech in its 13 other languages, it also had the lowest average of the models we tested there. Parakeet Ultra was left out of that average because it does not know all 13. These recordings were not dictation, and the models may have heard them during training.
- **Cohere Small** knows the same 14 languages as Cohere Large in a much smaller download.
- **Whisper** covers 99+ languages. Choose it if it knows a language the other models do not.

To see every language a model knows before you choose it, click the number under **Languages** in the model list, or the **?** beside it. Opening the list does not select or download the model. You can do this in **Dictation Settings** > **Engine**, on **EnviousMeet** > **Transcription**, and in the speech model list of [Transcribe a File](/help/transcribe-a-file/).

### Languages the Cohere models know

Cohere Large and Cohere Small know the same 14 languages: Arabic, Chinese, Dutch, English, French, German, Greek, Italian, Japanese, Korean, Polish, Portuguese, Spanish and Vietnamese.

A Cohere model writes only these languages. With **Spoken language** on **Automatic**, speech in another language often comes out as wrong text. If you speak a language outside the 14, use Whisper, or Parakeet Ultra if it is one of its 25.

When no language is set, the model list and the **Automatic** language row warn you that Cohere supports 14 languages. The warning is only a reminder: it cannot detect or correct speech in another language.

### When a model does not know your language

When you have set a language, EnviousWispr asks before it lets a model meet a language it does not know. On **Automatic**, no language is set, so there is nothing to check.

- **Switching models.** If your **Spoken language** is set and you pick a model that does not know it, a box says the model does not know that language. If you switch, **Spoken language** changes to **Automatic** and you cannot dictate in that language. Click **Keep** with your current model's name to stay where you are (or **Cancel** if no model is in use), or **Switch anyway**. When the model is not downloaded yet, the button says **Download & use anyway**.
- **Choosing a language.** In the **Dictation language** window, Whisper lists its languages under **ALL LANGUAGES**. With another model, the languages it knows are under **WORKS WITH** and the model's name, and the ones it does not know are under **NEEDS ANOTHER MODEL**. Choosing one of those opens a box. If a model that knows the language is on your Mac, the box names it: click **Use** with its name. If none is, the box names the models that know it: click **See models** to open the model list.
- **Files.** In [Transcribe a File](/help/transcribe-a-file/), if you set a file's language (**Change** beside **Language** on **Set up**) and pick a model that does not know it, a warning box appears. Clicking **Use anyway** or **Download & use anyway** changes the file's language to **Automatic**.
- **Meetings.** In [EnviousMeet](/help/enviousmeet-record-a-meeting/), if the meeting model is not on your Mac or does not know the **Transcript language** you set, the meeting is transcribed with a model on your Mac that knows it. If none does, it is transcribed on **Automatic** with a model on your Mac. When another model is used, the meeting in History says which one and why.

### What Setup suggests

Setup shows all four models and marks the one it suggests **Recommended**, based on your language and your Mac, when that model can be chosen. A model that does not know your language is shown but cannot be chosen. If the download runs out of disk space, Setup can offer **Choose another speech model**; in that list, a model that will not fit says **Not enough space** and cannot be chosen. Only the model you choose downloads.

On a Mac with an M1-family chip, or with less than 16 GB of memory, Setup suggests Cohere Small where it would otherwise suggest Cohere Large. When Cohere Large knows your language and can be chosen, it shows **Slower on this Mac** under it, and you can still choose it. The model list in **Dictation Settings** shows the same note.

### Switch to another speech model

1. **Open the model list.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and go to **Dictation Settings** > **Engine**. Under **SPEECH MODEL**, click **Change**, or **Choose** if the card says **No model in use**.
2. **Pick a model.** Click **Use** beside a model that is on your Mac, or **Download & use** beside one that is not. Your current model stays in use until the new one is ready. **Pause** stops a download and **Resume** continues it.
3. **Set the language.** The section under the card is named after your model. Use its **Spoken language** row to set your language, or leave it on **Automatic**.

The change applies to your next recording.

### A file or a meeting can use a different model

Dictation, files and meetings each have their own choice.

- **Transcribe a File** lets you pick a model for each file: click **Change** beside **Speech model** on **Set up**. That choice applies only to that file, and dictation keeps its own model.
- **EnviousMeet** has its own **Transcription model** on the **Transcription** tab. If you dictate during a meeting while the two use different models, both models load and your Mac can slow down.

### Faster Transcription and the Cohere models

Cohere models transcribe after you stop recording, so **Faster Transcription** is not available with them. To transcribe while you speak, use Parakeet Ultra, or Whisper with a language selected. To see words on screen while you speak, use [Live Preview](/help/live-preview-words-on-screen/).

### The wrong alphabet shows up in my dictation

On Parakeet Ultra, you can stop stray letters from another alphabet, such as Greek or Cyrillic turning up in a German dictation. Set your language in the **Spoken language** row under **Dictation Settings** > **Engine**. This cannot tell apart two languages that share one alphabet, such as German and Dutch. See [Multi-Language Dictation](/help/multi-language-dictation/).

### Dictation is slow or misses my language

If one model feels slow or keeps missing your language, try another that knows your language. Speed depends on your Mac, the model you chose, and how long you spoke. If a transcription fails, start another recording. If it keeps failing, see [App crashes or the speech engine stops](/help/app-crashes-or-asr-engine-crashes/).

To free disk space, remove a model you do not use: [Model Downloads and Management](/help/model-downloads-and-management/) shows how.

### What happens between speaking and pasting

When you finish a recording, EnviousWispr does five things in order. Knowing the order helps you find where a delay or an unexpected change came from.

1. **Trim the audio.** EnviousWispr can trim silence before a batch transcription. The exact trimming depends on the model, and it may keep the full recording when trimming would remove too much. Where Faster Transcription is available and on, it also processes audio while you speak.
2. **Transcribe the speech.** Your chosen model reads the audio and writes out the text.
3. **Clean up the text.** A snippet you said is expanded first. Then your custom words are applied, filler words are removed, spoken emoji are converted, and numbers, dates and times are written the way you would type them. This step always runs, whatever your AI Polish setting is, and each part has its own setting.
4. **Polish the text.** If AI Polish is on, it runs on the cleaned-up text. Switch **Enable AI Polish** off under **AI Polish** to skip this step.
5. **Paste the result.** The finished text goes into the text box you were working in. With AI Polish on, **Use what’s on screen** (in **Dictation Settings** > **Clipboard**) can spell names the way your window shows them and lay out an email greeting and sign-off.

With AI Polish off, differences can still come from speech recognition or the clean-up settings. Turning off AI Polish rules out its rewrite; it does not rule out a recognition mistake.
