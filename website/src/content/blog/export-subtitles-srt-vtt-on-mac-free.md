---
title: "Export Free SRT and WebVTT Subtitles on Mac"
description: "Turn timed audio files, video tracks, and finished EnviousMeet calls into SRT (.srt) and WebVTT (.vtt) subtitles with optional speaker names on your Mac."
topic: tips-troubleshooting
pubDate: 2026-12-19
updatedDate: 2026-12-27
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
    answer: "No. Subtitle export works only for imported audio or video files in Transcribe a File and finished EnviousMeet meetings that have timing data. Regular voice dictations aren't eligible."
  - question: "How do I put real speaker names in the subtitle file?"
    answer: "When EnviousWispr finds more than one speaker, click a placeholder like Speaker 1 in Transcribe a File or History, type the person's name, and press Return. The save dialog then includes an Include speaker names checkbox, checked by default."
  - question: "Why does EnviousWispr say timing is unavailable for cleaned text?"
    answer: "AI Polish can occasionally rewrite a passage so it no longer maps back to word or phrase timestamps. For file transcripts in Transcribe a File or History, switch from Cleaned to Original and export from there if original timing is available."
---

Uploading an unpublished product demo or client interview to a paid transcription site just to grab an `.srt` file risks privacy and costs per minute.

With EnviousWispr, a free Mac dictation app (Apple Silicon, macOS 14 or newer, GPLv3), you can export **SRT (.srt)** and **WebVTT (.vtt)** subtitles locally on your Mac. Timed cues export from audio or video files processed in **Transcribe a File** and from finished **EnviousMeet** recordings.

## Export subtitles from audio and video files

**Transcribe a File** runs speech recognition and speaker detection right on your Mac. It reads `m4a`, `mp3`, `wav`, `aiff`, `caf`, `mp4`, `mov`, and `flac` files. For video files, it pulls the words from the audio track and leaves your original file untouched.

Start from **Transcribe a File** in the sidebar, or choose **Transcribe a File...** from the menu bar. You can also share a file directly from Finder, Voice Memos, or QuickTime using **Share** > **Transcribe with EnviousWispr** (turn it on once under **Share** > **Edit Extensions**).

Once transcription finishes:

1. **Rename speakers if needed.** If EnviousWispr found more than one speaker, click a placeholder like **Speaker 1**, type the person's name, and press Return to update every turn.
2. **Find the file types.** On the **Done** step, look under **Take it with you**. In a narrow window or beside a video, click **Save as…** (or **Save cleaned as…** if you're viewing **Marked up** text).
3. **Pick a subtitle format.** Choose **Subtitles (.srt)** for video editors or **Web subtitles (.vtt)** for web players. The **Save as…** menu calls them **SRT (.srt)…** and **WebVTT (.vtt)…**. If they are disabled, see the timing rules below.

Your finished transcript is saved under **History** > **Transcripts** as well.

## Export subtitles from History and finished meetings

Any file transcript or finished **EnviousMeet** call saved in **History** can export subtitles later without re-transcribing the audio:

1. Open **History** and pick **Transcripts** or **Meetings**.
2. Open the item, click the **More** (`···`) button, and hover over **Export subtitles**.
3. Choose **SRT (.srt) · Video editors** or **WebVTT (.vtt) · Web players**.

Any speaker names you already entered stay saved in **History**, so exported cues carry those names automatically:

```text
1
00:00:02,140 --> 00:00:05,820
Nadia Patel: Let's review the launch checklist before noon.
```

WebVTT (`.vtt`) looks nearly identical, starting with a `WEBVTT` line at the top and using a period instead of a comma before milliseconds (`00:00:02.140 --> 00:00:05.820`).

## Speaker names, models, and timing limits

When EnviousWispr finds more than one speaker, the save dialog shows an **Include speaker names** checkbox, checked by default. Leave it checked to prefix cues with who is talking, or uncheck it for plain captions; cues still wrap up to two lines either way. When only one speaker is found, that checkbox stays hidden.

A few rules determine when subtitle export is available:

- **Your speech model determines timestamp detail.** **Parakeet Ultra** captures word timings across 25 European languages. **Whisper** captures phrase timings across 99+ languages (including Chinese, Japanese, and Thai). **Cohere Large** and **Cohere Small** capture phrase timings, and word timings where they can, across 14 languages. If timing data is missing or incomplete, subtitle export stays unavailable.
- **Regular dictations aren't eligible.** Keybind dictations don't keep subtitle timelines, so **Export subtitles** applies only to **Transcribe a File** imports and finished **EnviousMeet** sessions.
- **Cleaned vs. Original fallback on file transcripts.** On file transcripts in **Transcribe a File** or **History** > **Transcripts**, AI Polish can occasionally rewrite text in a way that breaks timestamp alignment. When the menu notes cleaned timing is unavailable, switch from **Cleaned** to **Original** to export using the original timestamps (this fallback applies to file transcripts, not EnviousMeet meetings).
- **Tight speaker overlaps.** If two people talk over each other in a very short gap, adding speaker names can prevent cues from fitting. EnviousWispr warns you so you can re-export with **Include speaker names** unchecked.

## What stays on your Mac

Your recordings and video files never leave your Mac: transcription, speaker detection, timestamp alignment, and `.srt` or `.vtt` export all run locally with no per-minute fees or upload limits. If you opt into a cloud AI Polish provider or cloud **EnviousMeet** summary engine (OpenAI via your ChatGPT Plus/Pro plan or API key, Gemini, Claude, or hosted Ollama), only text and instructions (plus notes and meeting details for cloud meeting summaries) go straight to that provider under your own account; see [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) for full details.

Learn every option in [Transcribe a File](/help/transcribe-a-file/), manage multi-voice transcripts in [Speaker Labels in Transcribe a File](/help/transcribe-a-file-speaker-labels/), and see how saved items work in [History](/help/transcript-history/).
