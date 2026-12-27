---
title: "Model Downloads and Management"
description: "How the speech models are downloaded, and how to free the memory and disk they use."
category: "speech-engines"
section: "Transcription"
order: 3
keywords: ["download model", "model download", "stuck downloading", "download failed", "try again", "resume download", "how big", "disk space", "gb", "storage", "redownload", "model files", "where are the models", "unload model", "free memory", "remove model", "remove a model", "cohere", "cohere large", "cohere small", "download & use"]
related: ["uninstalling-enviouswispr"]
updated: 2026-12-27
deflection: "can_resolve"
---
EnviousWispr keeps its speech models on your own Mac rather than on a server, which is what lets your audio stay on the device. The trade is a download the first time and some disk space to manage afterwards.

Each download is checked before it is used, so a broken or half-finished file is never loaded.

### How big are the speech model downloads?

| Speech model | Download |
| --- | --- |
| Parakeet Ultra | 632 MB |
| Cohere Large | 1.4 GB |
| Cohere Small | 386 MB |
| Whisper | 886 MB |

- **The model you choose in Setup.** Setup downloads it for you, and you watch the progress as it goes.
- **The other models.** To add one, go to **Dictation Settings** > **Engine**, click **Change** under **SPEECH MODEL** (or **Choose** if the card says **No model in use**), and click **Download & use** beside it. Your current model stays in use until the new one is ready. [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/) compares them.
- **After an update.** EnviousWispr can download a replacement for an older model by itself. If your Mac still uses the older Parakeet model, Parakeet Ultra can download in the background while dictation keeps working.
- **If you used Whisper before.** Older versions ran Whisper on WhisperKit with a larger model, under the name All Languages. If it was your engine when you updated to the current version, EnviousWispr downloads the new model by itself and deletes the old one it had downloaded. Until the download finishes, a recording tells you the model is not downloaded yet. If the download pauses or fails, open the model list under **Dictation Settings** > **Engine** and click **Resume** or **Try Again** beside Whisper.

### A model download is stuck or failed

EnviousWispr retries some temporary network problems by itself. Anything else stops and gives you a button.

1. **Open settings.** Go to **Dictation Settings** > **Engine**.
2. **Open the model list.** Under **SPEECH MODEL**, click **Change**, or **Choose** if the card says **No model in use**. The download's status shows on the model's row, such as **Downloading 40%**, **Paused at 40%**, or why it stopped.
3. **Use the button.** Click **Try Again** after a failure, or **Resume** after a pause. **Pause** stops a download that is running and keeps what it has saved.

### AI polish download in the menu bar

While your EG-1 or S1-mini AI polish model downloads after setup, the EnviousWispr menu shows **AI polish downloading · NN%**. After setup, once the download finishes and the model is ready, EnviousWispr can show **AI polish download complete** once.

The download continues only while EnviousWispr is open. If you quit before it finishes, the download stops. When some of it was saved, the menu shows **AI polish download paused · Resume** next time; click it to continue from where it stopped. If the menu shows no Resume line, start the download again in **AI Polish**.

### Other downloads

The [Self-Learning Dictionary](/help/self-learning-dictionary/) needs no download. Its small model is built into the app and works with every AI Polish option, including **Off**. If an earlier version downloaded dictionary models, EnviousWispr deletes those files after you update.

[EnviousMeet](/help/enviousmeet-record-a-meeting/) downloads **Speaker labels** in two parts of about 199 MB each: one for live speaker labels and one for finished calls. Finishing EnviousMeet setup starts the download. Its **Download**, **Cancel** and **Remove** buttons are on the **Transcription** tab of the **EnviousMeet** page.

**EG-M**, EnviousMeet's on-Mac summary model (about 6.5 GB), downloads on the **Summaries** tab of the **EnviousMeet** page when **EG-M** is selected. Once EnviousMeet setup is complete, EnviousWispr can download it automatically on a supported Mac if **EG-M** is selected, EnviousMeet is idle and you have not cancelled or removed the download. Its **Download**, **Cancel** and **Remove Model** buttons are on **EnviousMeet** > **Summaries**.

### Free up memory

The speech model stays in your Mac's memory between dictations, so there is nothing to load next time. To get the memory back, go to **Dictation Settings** > **Engine** and change **Unload model after**.

It is set to **Never** by default, so the model stays loaded. The other choices unload it after 2, 5, 10 or 15 minutes or 1 hour of not being used, or **Immediately** after every recording. Each one costs a short wait the next time you dictate.

After EnviousWispr unloads a speech model to save memory, your next recording starts right away while the model reloads. If you stop before it finishes loading, the pill shows **Transcribing in a moment…** and your text arrives when the model is ready. EnviousWispr waits up to 5 minutes; after that, it shows an error and discards the recording. The first load after you install or open EnviousWispr is different: wait for it to finish before you record.

The on-Mac AI polish models, EG-1 and S1-mini, have their own setting: **Unload polish model after** in **AI Polish**. It is also set to **Never** by default. Once unloaded, the model reloads on your next dictation, so that dictation may take a moment longer. EG-1 loads after you stop speaking, not while you are speaking.

### Free up disk space

You can remove local models you no longer need and download them again later.

- **Remove a speech model.** Wait until dictation has finished and any meeting has finished recording and processing:
  1. **Open the model list.** Open **Dictation Settings** > **Engine**, click **Change** under **SPEECH MODEL** (or **Choose** if the card says **No model in use**), then click **Remove a model** at the bottom of the list. The same list opens from **EnviousMeet** > **Transcription** by clicking **Change** or **Choose** on the **Transcription model** row. The bottom of the list shows how much space your speech models use.
  2. **Pick the model and confirm.** Click **Remove** beside any of the four models, including the one you use, and confirm. For a model nothing uses, the box says how much space it frees. In **Dictation Settings**, if dictation uses it, the box says "Dictation won't work until you choose or download a model." when another model is on your Mac, or "Dictation won't work until you download a model." when it is the last one. Removing it from **EnviousMeet** shows how much space it frees and its own warning, which also says when meetings will use another model or get no transcript.
  3. **Bring a model back or clean up if interrupted.** A removed model never downloads again on its own: click **Download & use** beside it to bring it back. If a removal stops part-way, the model's row offers **Remove leftover files**.
- **Remove the Universal preview model.** Open **Dictation Settings** > **Live Preview**, click **Change**, and click **Remove** on the Universal card. The same **Remove** is on **EnviousMeet** > **Transcription**: click **Change** on the **Live Preview** row. Choose Universal again to request the download. If EnviousMeet asks you to choose a language, pick one first. A download requested during a meeting waits until the meeting ends.
- **Remove an older WhisperKit copy.** Some older versions left a copy of the old All Languages model in a folder other apps share. [Uninstalling EnviousWispr](/help/uninstalling-enviouswispr/) shows how to find and remove it.
- **Remove EG-M.** Open **EnviousMeet** > **Summaries**, select **EG-M** and click **Remove Model**.
- **Remove an EG-1 size.** EG-1 is the polish model EnviousWispr built, in three sizes: EG-1, EG-1 Mini and EG-1 Micro. Open **AI Polish**, and click **Remove** on the card of the size you want to remove. Each installed size has its own **Remove**, so you can keep one size and remove another. If an upgrade of EG-1 was paused, its card shows **Resume upgrade** or **Finish upgrade** instead.
- **Remove S1-mini.** S1-mini is the small polish model made by Superwhisper. Its card on the **AI Polish** page has a **Remove Model** button once it is installed and ready.
- **Remove Ollama models.** Local Ollama models are removed from the same **AI Polish** page. Hosted Ollama models cannot be removed, because there is nothing on your Mac to remove.

### Dictation is slow to start

How quickly a dictation starts is a separate setting, on the **Microphone** tab of **Dictation Settings**. See [First Word Gets Cut Off](/help/first-word-gets-cut-off/).
