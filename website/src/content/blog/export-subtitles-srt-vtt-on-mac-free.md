---
title: "Export Free SRT and WebVTT Subtitles on Mac"
description: "Turn audio files, video tracks, and finished EnviousMeet meetings into timed SRT (.srt) and WebVTT (.vtt) subtitles with optional speaker names right on your Mac."
topic: tips-troubleshooting
pubDate: 2026-12-19
tags: ["subtitles", "srt", "webvtt", "transcribe a file", "enviousmeet"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "export srt subtitles mac free"
  - "webvtt generator mac offline"
  - "video to srt mac"
  - "transcribe video to subtitles mac"
  - "enviouswispr subtitles"
faqs:
  - question: "What is the difference between SRT and WebVTT?"
    answer: "SRT (.srt) is the standard format supported by desktop video editors like Final Cut Pro, DaVinci Resolve, and Premiere. WebVTT (.vtt) is built for HTML5 web video players and browsers."
  - question: "Can I export subtitles from my regular voice dictations?"
    answer: "No. Subtitle export in v2.6.3 is available only for imported audio or video files in Transcribe a File and finished EnviousMeet meetings, because those transcripts keep the timing data needed for cues. Ordinary dictations are not eligible."
  - question: "How do I put real speaker names in the subtitle file?"
    answer: "Rename speakers in Transcribe a File or History before exporting (click Speaker 1, type the name, and press Return). When a recording has multiple speakers, the save dialog includes an Include speaker names checkbox, checked by default."
  - question: "Why does EnviousWispr say timing is unavailable for cleaned text?"
    answer: "AI Polish can occasionally rewrite a passage in a way that cannot map back to word or phrase timestamps. Switch the transcript view from Cleaned to Original and export subtitles from the original timed text."
---

Uploading an unpublished product demo or client interview to a paid transcription site only to download an `.srt` file wastes both money and privacy. **EnviousWispr** is a free, open-source (**GPLv3**) dictation app for Apple Silicon Macs (macOS 14 Sonoma or later, plus a separate Android app), and version 2.6.3 adds free, local **SRT (.srt)** and **WebVTT (.vtt)** subtitle export.

You can generate timed subtitle cues right on your Mac from two sources: audio or video files run through **Transcribe a File**, and finished **EnviousMeet** recordings.

## Export subtitles from audio and video files

**Transcribe a File** runs entirely locally on your Mac for speech recognition and speaker detection, and supports **m4a, mp3, wav, aiff, caf, mp4, mov, and flac** files (for video files, EnviousWispr reads the audio track without altering your video).

You can start from **Transcribe a File** in the sidebar, choose **Transcribe a File...** from the menu bar, or send a file straight from Finder, Voice Memos, or QuickTime using the **Mac Share menu** (**Share** > **Transcribe with EnviousWispr**, enabled once under **Share** > **Edit Extensions**).

Once transcription finishes:

1. If the recording has multiple voices, click any placeholder like **Speaker 1**, type the person's real name, and press Return to update every turn.
2. On the **Done** step, open the **Save as…** menu (or **Save cleaned as…** if viewing cleaned or marked-up text).
3. Choose **SRT (.srt)…** for video editors or **WebVTT (.vtt)…** for web players.

Your original audio or video file stays untouched, and your transcript also saves to **History** > **Transcripts**.

## Export subtitles from finished meetings and History

Any imported transcript or finished **EnviousMeet** call saved in **History** can also be exported as subtitles later without re-transcribing the recording:

1. Open **History** and select **Transcripts** or **Meetings**.
2. Open the item you want, click the `···` (**More**) menu, and hover over **Export subtitles**.
3. Pick **SRT (.srt) · Video editors** or **WebVTT (.vtt) · Web players**.

If you already renamed speakers in a call or file transcript, those names stay attached in **History** and carry straight into the exported cues:

```text
1
00:00:02,140 --> 00:00:05,820
Maya Chen: Let's review the launch checklist before noon.
```

## Optional speaker names and timing rules

When a transcript includes more than one speaker, macOS opens the save panel with an **Include speaker names** checkbox, checked by default. Leave it on to prefix cues with who is talking, or uncheck it for clean single-line captions.

A few honest rules govern when subtitle export works:

- **Requires usable timing:** Subtitle export needs word-level or phrase-level timestamps from transcription. **Fast** (Parakeet, 25 European languages) captures word timings, while **All Languages** (Whisper Large v3 Turbo, 99+ languages including Chinese, Japanese, and Thai) captures phrase timings.
- **Ordinary dictations are not eligible:** Short everyday dictations from your keybind do not store subtitle timelines, so **Export subtitles** applies only to **Transcribe a File** imports and finished **EnviousMeet** sessions.
- **Cleaned vs. Original fallback:** If AI Polish rewrites a cleaned transcript in a way that breaks alignment with the underlying timestamps, the menu lets you know that cleaned timing is unavailable. Switch to the **Original** transcript view and export from there.
- **Tight speaker overlaps:** If two speakers talk rapidly over each other inside a brief window where adding `"Speaker Name:"` prevents cues from fitting cleanly, EnviousWispr warns you and lets you re-export with **Include speaker names** unchecked.

## What stays on your Mac

Transcription, speaker separation, timestamp alignment, and `.srt` / `.vtt` file export all run on your Mac with zero per-minute fees and no upload limits. If you pick an on-device polisher (**EG-1**, **Apple Intelligence** on macOS 26+, **S1-mini**, or a **downloaded Ollama model**), your audio and transcript text stay on your Mac. If you choose a cloud polisher (**OpenAI**, **Gemini**, **Claude**, or a **hosted Ollama model**), only the transcript text goes to that provider under your account; your audio or video file never leaves your Mac.

Learn every option in [Transcribe a File](/help/transcribe-a-file/), manage multi-voice transcripts in [Speaker Labels in Transcribe a File](/help/transcribe-a-file-speaker-labels/), read about [EnviousMeet](/help/enviousmeet-record-a-meeting/), and see how saved items work in [History](/help/transcript-history/).
