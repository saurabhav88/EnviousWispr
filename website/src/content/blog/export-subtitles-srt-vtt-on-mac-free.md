---
title: "Export Free SRT and WebVTT Subtitles on Mac"
description: "Turn timed audio files, video tracks, and finished EnviousMeet calls into SRT (.srt) and WebVTT (.vtt) subtitles with optional speaker names on your Mac."
topic: tips-troubleshooting
pubDate: 2026-12-19
updatedDate: 2026-12-20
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
    answer: "SRT (.srt) is the standard format for desktop video editors like Final Cut Pro, DaVinci Resolve, and Premiere. WebVTT (.vtt) is built for HTML5 web video players and browsers."
  - question: "Can I export subtitles from my regular voice dictations?"
    answer: "No. Subtitle export in v2.6.3 works only for imported audio or video files in Transcribe a File and finished EnviousMeet meetings that have usable timing data. Ordinary dictations are not eligible."
  - question: "How do I put real speaker names in the subtitle file?"
    answer: "When EnviousWispr detects multiple speaker labels, click a placeholder like Speaker 1 in Transcribe a File or History, type the person's name, and press Return. The save dialog then includes an Include speaker names checkbox, checked by default."
  - question: "Why does EnviousWispr say timing is unavailable for cleaned text?"
    answer: "AI Polish can occasionally rewrite a passage in a way that no longer maps back to word or phrase timestamps. For file transcripts with usable original timing in Transcribe a File or History, switch from Cleaned to Original and export from there."
---

Uploading an unpublished product demo or client interview to a paid transcription site to download an `.srt` file wastes both money and privacy.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs on macOS 14 Sonoma or later, licensed under GPLv3, with a separate free Android app. In version 2.6.3, the Mac app adds free, local **SRT (.srt)** and **WebVTT (.vtt)** subtitle export.

You can export timed cues right on your Mac from two sources when usable timing data is present: audio or video files run through **Transcribe a File**, and finished **EnviousMeet** recordings.

## Export subtitles from audio and video files

**Transcribe a File** runs speech recognition and speaker detection on your Mac. It reads `m4a`, `mp3`, `wav`, `aiff`, `caf`, `mp4`, `mov`, and `flac` files. For videos, it reads only the audio track and leaves your file untouched.

Start from **Transcribe a File** in the sidebar, or choose **Transcribe a File...** from the menu bar. You can also send a file from Finder, Voice Memos, or QuickTime using **Share** > **Transcribe with EnviousWispr**, enabled once under **Share** > **Edit Extensions**.

Once transcription finishes:

1. **Rename detected speakers.** If EnviousWispr detected multiple speaker labels, click a placeholder like **Speaker 1**, type the person's real name, and press Return to update every turn.
2. **Open Save.** On the **Done** step, click **Save as…**, or **Save cleaned as…** when viewing **Marked up** text.
3. **Pick a subtitle format.** When usable timing is available, choose **SRT (.srt)…** for video editors or **WebVTT (.vtt)…** for web players.

Your finished transcript also saves to **History** > **Transcripts**.

## Export subtitles from History and finished meetings

Imported file transcripts and finished EnviousMeet calls saved in **History** can be exported later without re-transcribing the audio, as long as usable timing is available:

1. Open **History** and pick **Transcripts** or **Meetings**.
2. Open the item, click the `···` menu, and hover over **Export subtitles**.
3. When enabled by usable timing, choose **SRT (.srt) · Video editors** or **WebVTT (.vtt) · Web players**.

If you already renamed detected speakers in a file transcript or call, those names stay saved in **History**. Exported cues carry those names automatically.

```text
1
00:00:02,140 --> 00:00:05,820
Maya Chen: Let's review the launch checklist before noon.
```

## Optional speaker names and timing rules

When a transcript has detected speaker labels for more than one speaker, macOS opens the save dialog with an **Include speaker names** checkbox, checked by default. Keep it checked to prefix cues with who is talking, or uncheck it for captions without speaker names. Subtitle cues can still wrap up to two lines either way. If multiple speaker labels were not detected, there are no speaker names to rename and the checkbox does not appear.

Four rules govern when subtitle export works:

- **Requires usable timing:** Export needs word-level or phrase-level timestamps from transcription. Parakeet Ultra captures word timings across 25 European languages, Whisper Large v3 Turbo captures phrase timings across 99+ languages, including Chinese, Japanese, and Thai, and Cohere Large and Cohere Small capture phrase timings, and word timings where they can, across their 14 languages. When usable timing is missing or incomplete, subtitle export options stay unavailable.
- **Ordinary dictations are not eligible:** Keybind dictations do not store subtitle timelines, so **Export subtitles** applies only to **Transcribe a File** imports and finished **EnviousMeet** sessions.
- **Cleaned to Original fallback on file transcripts:** For file transcripts in **Transcribe a File** or **History** > **Transcripts**, AI Polish can rewrite text in a way that breaks timestamp alignment. When the menu notes that cleaned timing is unavailable, switch from **Cleaned** to **Original** and export from there if usable original timing exists.
- **Tight speaker overlaps:** When speakers talk over each other in a brief gap, adding speaker names can keep cues from fitting. EnviousWispr warns you so you can re-export with **Include speaker names** unchecked.

## What stays on your Mac

Transcription, speaker detection, timestamp alignment, and `.srt` or `.vtt` export run locally on your Mac with no per-minute fees and no upload limits.

If you pick an on-device polisher, such as EG-1, Apple Intelligence on macOS 26+ when turned on, S1-mini, or a downloaded Ollama model, both your file and transcript stay on your Mac. If you choose OpenAI, Gemini, Claude, or a hosted Ollama model, EnviousWispr sends the transcript text, cleanup instructions, and any applicable custom words straight to that provider under your account. For finished EnviousMeet calls, summary text depends on your separate **Summary engine** choice under **EnviousMeet** > **Summaries**: EG-M, Apple Intelligence on macOS 26+ when turned on, and downloaded Ollama models keep summaries local, while cloud summary engines send meeting text and details. Your audio or video file never leaves your Mac.

Learn every option in [Transcribe a File](/help/transcribe-a-file/), manage multi-voice transcripts in [Speaker Labels in Transcribe a File](/help/transcribe-a-file-speaker-labels/), and see how saved items work in [History](/help/transcript-history/).
