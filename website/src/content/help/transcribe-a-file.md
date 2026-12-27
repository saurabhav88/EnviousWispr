---
title: "Transcribe a File"
description: "Turn a voice memo, lecture, meeting or video you already have into clean text on your Mac, and choose the speech model and cleanup."
category: "features"
section: "Transcribe a File"
order: 8
keywords: ["transcribe a file", "share menu", "transcribe with enviouswispr", "import audio", "voice memo", "meeting recording", "lecture", "podcast", "mp3", "m4a", "video to text", "transcript", "file transcription", "audio to text", "file won't open", "no speech found", "no sound in file", "drag a file", "how long will it take", "speech model", "cohere", "language of this file", "no ai polish", "watch the video", "locate original", "marked up", "not fully polished"]
related: ["transcribe-a-file-speaker-labels", "transcript-history", "choosing-a-speech-engine-parakeet-vs-whisperkit", "choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini", "ai-polish-and-cloud-data"]
updated: 2026-12-27
deflection: "can_resolve"
---
Your recording never leaves your Mac. When it has more than one voice and the app can tell them apart, the transcript comes back as speaker turns; see [speaker labels](/help/transcribe-a-file-speaker-labels/).

### Open Transcribe a File

There are three ways in.

- **From the sidebar.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and click **Transcribe a File** in the sidebar.
- **From the menu bar.** Click the EnviousWispr icon and choose **Transcribe a File...**. It sits right under **Start Recording**, the other way to get words in.
- **From the Share menu.** In Finder, Voice Memos, QuickTime, or another app that can share a file, select one audio or video file, open **Share**, and choose **Transcribe with EnviousWispr**. Transcribe a File opens, reads the file, and goes to **Set up**. Check your settings there, then click **Start transcription**. Your original file is not changed. The first time you use it, turn the action on in Finder under **Share** > **Edit Extensions**. It works once you finish setting up EnviousWispr. If EnviousWispr says an import is already in use, finish or clear it and share again. If it declines the file for another reason, follow the message shown. History saves the transcript of a shared file; to play the recording, click **Locate original…** and choose the original file.

### Which files can I transcribe?

Click **Choose a file** or drag a file onto the page. Supported formats are **m4a, mp3, wav, aiff, caf, mp4, mov**, and **flac**. If the file opens cleanly, you go straight to **Set up**. For a video, the transcript comes from its audio, and you can [watch the picture](#can-i-watch-the-video) afterward.

### Why won't my file transcribe?

A window opens to explain what went wrong: the file could not be opened, there is no sound in it, no speech was found, the app is busy with a dictation or another file, or the model you picked is not downloaded. Use the button in that window to take the next step, such as **Choose another file**, **Try again**, or **Download**.

### How does transcribing a file work?

There are four steps, and the bar at the top shows where you are.

1. **Choose a file.** Click the box or drag a file onto it.
2. **Set up.** Under **How it will run**, you can review the **Speech model**, **AI polish**, **Language**, and **Speaker labels** for this file. New files start with your dictation speech model, your current AI polish choice for files, and automatic language and speaker labels, so you can often just click **Start transcription**. To adjust the speech model, AI polish, or language first, click **Change** beside it. You can also play the file here to make sure you picked the right one.
3. **Working.** You can watch the progress, the time left or an estimate, and counts such as **Speakers found**. Click **Stop** at the top to end the run. Dictation stays paused until the run finishes.
4. **Done.** Your finished transcript appears here, along with all the ways you can work with it.

The speech model and the language apply to this file only. Your AI polish choice is kept for the next file.

**You can leave the page while it works.** If you are on another page or in another app when the run ends, a card under the menu bar icon says **Your transcript is ready** or **Your file needs attention**. Click **Open** to go to it.

### Which speech model should I pick?

All four speech models run on your Mac. Click **Change** beside **Speech model** on **Set up**, pick a row, and click the **Use** button at the bottom. This choice applies only to this file; dictation keeps its own model.

| | Parakeet Ultra | Cohere Large | Cohere Small | Whisper |
|---|---|---|---|---|
| The app calls it | Fastest | Most accurate | Smallest | Most languages |
| Languages | 25 European | 14 | 14 | 99+ |

The **Time** column shows how long speech to text should take for your file. Those times were measured on a newer Mac, so an older Mac takes longer, and AI polish and speaker labels add extra time.

**See a model's languages.** Click the language count, or the **?** beside it. A list opens without selecting or downloading the model.

**Set the language.** Click **Change** beside **Language** and pick the main language spoken in the file, or leave it on **Automatic** if you are not sure. For British spelling, pick **English (UK)**.

If you set a language and pick a model that does not support it, a warning appears. Choosing **Use anyway** or **Download & use anyway** changes the file's language to **Automatic**. To learn more about the four models, including the 14 languages the Cohere models support, see [Choosing a Speech Model](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).

### Which polisher should I pick?

The polisher rewrites the text for punctuation, capitalization, and flow, and formats lists. Click **Change** beside **AI polish** on **Set up** to see your options:

| Choice | Where it runs | What to know |
|---|---|---|
| **EG-1** | On this Mac | Our own model for cleanup and formatting lists. You can pick its size here; changing the size also changes it for dictation. |
| **Apple Intelligence** | On this Mac | Apple's on-device model. Needs macOS 26 or later. |
| **Ollama** | Depends on the model | Any model you run in Ollama. A model downloaded to your Mac sends nothing; a model that runs on Ollama's servers receives the text. The page says which kind your pick is when Ollama reports it. |
| **OpenAI** | Their servers, with your ChatGPT plan or your own key | The transcript and cleanup instructions are sent; the audio never is. |
| **Gemini** | Their servers, under your own key | The transcript and cleanup instructions are sent; the audio never is. |
| **Claude** | Their servers, under your own key | The transcript and cleanup instructions are sent; the audio never is. |
| **No AI polish** | Nowhere | Turns AI polish off for files only. Dictation is unchanged. Your regular cleanup settings still apply. |

S1-mini only appears in this list while your dictation or files are using it.

**Choose for files.** Pick a row and click the **Use** button at the bottom, or click **Cancel** to keep your previous choice. Until you pick one here, files follow your dictation's polish choice. After that, the two are separate.

**Go back to following dictation.** Click **Use dictation's polish settings**. This button appears whenever your file choice differs from your dictation setting.

If a polisher needs setup (a key, a ChatGPT sign-in, a download, or Ollama not running), the setup appears on this page and the **Use** button stays disabled until it is ready. See [Choosing an AI provider](/help/choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini/) for the trade-offs.

### What cleanup runs if I choose no polisher?

The automatic fixes run first, whichever polisher you pick, including none:

- Numbers and dates are written as figures.
- Your custom words are applied when **Enable Dictionary** is on under **Dictionary**.
- Filler words are removed when **Remove filler words** is on under **Dictation Settings** \> **Engine**. Spoken emoji has its own switch there.

### How long will it take?

**Set up** shows an estimate such as "Ready in about 3 minutes" before you start. It depends on your file's length, the speech model you chose, and whether AI polish is on. Actual time also depends on your Mac, so treat the estimate as a guide.

On **Working**, the heading starts with the estimate and switches to the time left once cleanup is far enough along to judge. The Cohere models do not report progress, so while one is transcribing you see the elapsed time and a typical time for the file.

### How do I stop a transcription?

Click **Stop** at the top of **Working** at any time. What you keep depends on how far the run got:

- **Still transcribing:** nothing, because no words exist yet.
- **Still finding the speakers:** the words with no labels.
- **Cleaning:** during the first cleanup, every speaker turn with the raw transcription and speaker labels under each name. If you stop **Clean it again** after a completed cleanup, EnviousWispr restores the previous cleaned version.

Once words exist, Stop never throws them away. The details are in [speaker labels](/help/transcribe-a-file-speaker-labels/).

### What can I do with the finished transcript?

**Done** displays your transcript along with the word count, duration, speaker count, and whether it is **Saved to History**. Below that, you will see the speech model and the polish credit.

The credit reads **Polished by** followed by the polisher's name (including the EG-1 size) whenever it cleaned at least part of the transcript. Any turn the polisher could not finish shows **Not fully polished** beneath it, including sections that timed out during on-device cleanup. The credit reads **No AI polish** when AI polish is off for the file, or **No AI polish applied** when the polisher did not rewrite anything.

- **Listen to it.** Use the player under the transcript to listen at speeds from 0.75× to 2×. Click any timestamp in the text to jump to that spot, or use the play button on a turn when timestamps are hidden. If you see **Audio unavailable**, click **Locate original…** and choose the file.
- **Hear one speaker.** When there are two or more speakers with timestamps, you can listen to just one speaker from **Who is talking** beside the text, or from the speakers menu in a narrow window.
- **Switch views: Cleaned, Marked up, Original.** These views appear once at least part of the text has been cleaned up. **Cleaned** shows the text after cleanup, and **Original** shows the words as the speech engine heard them. **Marked up** shows both together: the old word appears in red with a strikethrough, followed by the new word in bold on green. Summary counts such as "1,204 words removed · 318 changed" appear above the text.
- **Show or hide times.** The **Timestamps** switch shows or hides the time each turn starts.
- **Copy, save or share.** In a wide window, **Take it with you** gives you **Copy everything**, **Subtitles (.srt)**, **Web subtitles (.vtt)**, **Plain text (.txt)**, and **Share…**. In a narrow window, or while a video is showing, **Save as…** contains the three file types. In **Marked up** view, copying, saving, and sharing use the cleaned text, not the markup.
- **Clean it again with a different polisher.** Click **Change the polish**, choose a polisher, click its **Use** button, and then click **Clean it again**. Your recording is not transcribed again.
- **Start over.** Click **New transcription** to clear the page for the next file. It asks before clearing if the transcript on screen is not saved.

### Can I watch the video?

Yes. When you transcribe a video file, **Done** plays the video along with the audio.

- **Where it is.** In a wide window, the video sits on the right above **Take it with you**. In a narrower window, it appears above the text. Click **Hide** to hide it and **Show video** to bring it back; your choice is remembered. Very small windows do not have room for the video.
- **Play and pause.** Click the video to play or pause. It stays in sync with the player, timestamps in the text, playing one speaker, and your chosen speed.
- **If the file moved.** The app plays your original file without keeping a copy, so it must still be on your Mac. If you see **Audio unavailable**, click **Locate original…** and select the file. Do the same for videos sent from the Share menu.
- **In History.** Open a transcript on the **Transcripts** tab to watch the same video there.

### Where is my finished transcript saved?

A finished transcript is saved in [History](/help/transcript-history/), and **Saved to History** on **Done** confirms it was saved. If saving fails, the Done step shows **This version is not saved** instead, and Copy, Save, and Share still work on the text in front of you.

In History, a transcript's card takes the name of the file it came from as its title until you rename it, so you can search for the recording by its file name. Imported transcripts are on the **Transcripts** tab of History. Click **Open** to read, play, transcribe again or delete one. For a shared file, choose **Locate original…** first to play it or transcribe it again. See [History](/help/transcript-history/).

When the original file plays from History, click **···** and choose **Show in Finder** to see it in Finder. EnviousWispr does not keep its own copy of imported files; if the original was moved and History cannot find it, choose **Locate original…** and select the file where it is now.

### Does my recording leave my Mac?

The recording stays on your Mac. Transcription and speaker detection always run locally, and so does the cleanup when you pick EG-1, Apple Intelligence, S1-mini or a downloaded Ollama model.

If you pick OpenAI, Gemini, Claude or a hosted Ollama model, the transcript text goes to that provider for cleanup, along with the instructions and any applicable custom words and credentials. Your audio is not sent. The page names the provider while the file is running and again when it is done. What each provider receives is in [AI polish and cloud data](/help/ai-polish-and-cloud-data/).
