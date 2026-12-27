---
title: "Live Preview"
description: "Seeing your words on screen while you are still speaking, and what to do when nothing appears."
category: "features"
section: "Recording"
order: 6
keywords: ["live preview", "preview", "see words as i speak", "see my words", "words on screen", "on screen preview", "while i speak", "recording pill", "watch it type", "is it hearing me", "nothing appears", "no words showing", "install new languages", "preview language", "preview engine"]
updated: 2026-12-27
deflection: "can_resolve"
---
Live Preview shows a rough draft of your words in the recording pill while you are still speaking, so you can see that EnviousWispr is hearing you. It is on unless you switch it off.

The preview is only a draft. It is thrown away when the recording ends and never changes the text that gets pasted. That text comes from your speech model, which is more accurate. Your voice and the preview text stay on your Mac.

### I see no words while I speak

Your dictation is not affected when the preview is empty, and an empty preview never means a lost recording. Check these in order.

1. **Read the status bar.** Open **Dictation Settings** > **Live Preview**. The bar at the top says whether the preview is off, ready, waiting for a download, or unavailable for your language. That answers most cases.
2. **Check the language.** If you speak one language and the preview is set to another, the pill may stay empty or show the wrong words. Click the language at the top of the **Live Preview** tab, or change it under **Dictation Settings** > **Engine**.
3. **Check for a missing language.** On the Apple engine, a language your Mac does not have needs a download first. The status bar says so and offers **Browse downloads**, which opens the list with that language already searched for. Until you download it, there is nothing to show.
4. **Check Faster Transcription.** On the Universal engine, the preview pauses when [Faster Transcription](/help/live-transcription-streaming-asr/) is on with Parakeet Ultra, or with Whisper while a language is set, so your dictation keeps its full speed. The status bar says **Paused while Faster Transcription works during recording** when this is the reason. Turn Faster Transcription off to see the preview again.

### Turn Live Preview on or off

1. **Open EnviousWispr.** Click the EnviousWispr menu bar icon and select **Open EnviousWispr**.
2. **Open Live Preview.** Click **Dictation Settings** in the sidebar, then **Live Preview**.
3. **Use the switch.** It is the switch on the **Show words while you speak** row at the top of the tab.

On a Mac that cannot run the selected engine, you get the ordinary recording bar while you dictate, and the status bar on this page says why.

### Live Preview or Faster Transcription

These are two different settings, and they are easy to mix up.

| | Live Preview | Faster Transcription |
|---|---|---|
| What you see | Words in the recording pill | Finished text pasted after you stop |
| Where the words go | Nowhere. They are discarded when you stop | Into whatever you are typing in |
| Changes your result | No | Yes, it is the result |
| Where to find it | **Dictation Settings** > **Live Preview** | **Dictation Settings** > **Engine** |

To watch your words appear while you talk, use Live Preview. [Faster Transcription](/help/live-transcription-streaming-asr/) does transcription work while you speak, but it still pastes the finished text after you stop.

### Apple or Universal: which preview engine

The preview needs its own small engine, separate from the one that produces your final text. Click **Change** under **Preview engine** on the **Live Preview** tab and pick one.

- **Apple** is built into macOS, so the engine itself needs no download. It needs **macOS 26 or later**, and it only recognizes languages your Mac has installed. Other languages are a download.
- **Universal** works on **macOS 14 and later** and covers more languages. It needs one optional **270 MB** download, which starts as soon as you choose Universal. Until the download finishes, the preview uses Apple, in your Live Preview language, if your Mac supports Apple's preview. If Universal was already your preview engine when you updated to the current version, EnviousWispr downloads its new model by itself. You can remove it from the same card to get the space back.

If you are on macOS 26 and Apple supports your language, use Apple. Choose Universal on older macOS versions, or when Apple does not support your language.

### The preview shows the wrong language

How the preview picks a language depends on your preview engine. This only matters when no dictation language is set, which appears as **Auto-detect language** (or **Automatic** with a Cohere speech model).

- **On Apple**, the preview follows the dictation language you chose on the **Engine** tab. When no language is set, it must pick one language before you start speaking, so it falls back to your Mac's language. Until you choose a language, the preview may stay empty or show the wrong language. Your dictation is separate: a Cohere model on **Automatic** still writes only its [14 languages](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/), and speech in another language often comes out as wrong text.
- **On Universal**, the preview uses your chosen dictation language. If no dictation language is set, it detects the language on its own as you speak.

To change the language, click the language at the top of the **Live Preview** page. This changes your dictation language everywhere in the app, not only for the preview. Pick the first row, **Auto-detect language** (**Automatic** with a Cohere model), to let the app choose for you.

### Add a language for the Apple engine

The **Languages** section appears on the **Live Preview** page only when the Apple engine is selected on macOS 26 or later.

1. **Open the list.** Under **Languages**, click **Install new languages**. It lists the languages that are not on your Mac yet.
2. **Download the one you need.** Each language is about 140 MB. Nothing downloads until you ask.
