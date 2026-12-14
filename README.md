<p align="center">
  <img src="assets/readme/icon.svg" width="80" alt="EnviousWispr icon" />
</p>

<h1 align="center">EnviousWispr</h1>

<p align="center">
  <strong>Talk naturally. Paste perfectly.</strong><br/>
  Free, on-device AI dictation and meeting notes for macOS.<br/>
  Powered by Apple Silicon. No account, no subscription, your voice never leaves your Mac.
</p>

<p align="center">
  <strong>New: <a href="#enviousmeet">EnviousMeet</a> (Beta).</strong> Premium meeting notes, free on your Mac. No bot joins your call.
</p>

<p align="center">
  <a href="https://github.com/saurabhav88/EnviousWispr/releases/latest"><img src="https://img.shields.io/github/v/release/saurabhav88/EnviousWispr?style=flat-square&label=latest&color=7c3aed" alt="Latest Release" /></a>
  <a href="https://enviouswispr.com/download?source=github_readme&utm_source=github&utm_medium=referral&utm_campaign=enviouswispr-evergreen-readme"><img src="https://img.shields.io/badge/download-DMG-black?style=flat-square" alt="Download DMG" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPLv3-7c3aed?style=flat-square" alt="License GPLv3" /></a>
  <a href="https://enviouswispr.com"><img src="https://img.shields.io/badge/web-enviouswispr.com-7c3aed?style=flat-square" alt="Website" /></a>
  <a href="https://x.com/EnviousLabs"><img src="https://img.shields.io/badge/follow-@EnviousLabs-black?style=flat-square&logo=x" alt="Follow on X" /></a>
</p>

<p align="center">
  <img src="assets/readme/hero.gif" width="720" alt="EnviousWispr hero - Talk naturally, paste perfectly" />
</p>

---

## Demo

https://github.com/user-attachments/assets/2655d632-1ad8-4a00-bac8-d6c3cc2f6aad

## Quick Start

Install with [Homebrew](https://brew.sh) (macOS 14+, Apple Silicon M1+):

```bash
brew install --cask saurabhav88/tap/enviouswispr
```

Or download [EnviousWispr.dmg](https://enviouswispr.com/download?source=github_readme&utm_source=github&utm_medium=referral&utm_campaign=enviouswispr-evergreen-readme) from the latest release, drag it to Applications, launch, grant **Microphone** and **Accessibility** permissions (plus **Automation** on first paste fallback), set your keybind on the Keybinds page, and start talking.

- **For meetings:** click **EnviousMeet** in the sidebar and follow the short setup. Then choose **Start Meeting Recording** from the menu bar, or let EnviousMeet offer to take notes when a call starts.
- **Optional AI polish:** turn on AI polish on the **AI Polish** page. Keep it fully on-device with **EG-1** (recommended, macOS 14+), **S1-mini** by Superwhisper, **Apple Intelligence** (macOS 26+), or an **Ollama model on your Mac**, or send text to a **hosted Ollama** model or OpenAI, Gemini, or Claude with your own API key (see [Privacy](#privacy)).

## Proof & Benchmarks

- **Independent 7-app review ([Mostly Mac on YouTube](https://www.youtube.com/watch?v=tkV_A_6HFRQ&t=385s)):** In a sponsor-free test of seven Mac dictation apps using identical passages, voice, and microphone on an M2 MacBook Pro, Mostly Mac ranked EnviousWispr **joint #1 overall at 8.5/10** (10/10 value, 8/10 accuracy, 7/10 features), tied with FluidVoice and ahead of paid WisprFlow (7.5/10 overall; WisprFlow scored 9/10 on accuracy alone). In the reviewer's tests, EnviousWispr was the only app of the seven to get dictated app names right. *(Reviewer's results, not ours.)*
- **On-device EG-1 benchmark ([`scripts/eval/`](scripts/eval/)):** On our own benchmark of **1,890 real dictation-cleanup cases**, our on-device **EG-1** model passed **93.7%**, ahead of GPT-5.4-mini (83.8%) and Gemini 3.5 Flash (92.6%) on the same cases with the same judge. This is our own benchmark, not an independent review; the eval harness and exact prompts are public so you can inspect them or run the harness with your own cases, while our personal dictation test cases stay private.
- **Open-source app, free custom model ([License](#license)):** The EnviousWispr application code (including EnviousMeet) is **open source under the [GPLv3](LICENSE)**. **EG-1** is our own free on-device polish model, downloaded separately under the [EG-1 Community Model License](EG-1-MODEL-LICENSE.txt) rather than the GPLv3 (free to use in EnviousWispr and for personal, research, or benchmarking use; no redistribution or commercial embedding).

## What is this?

EnviousWispr is a free Mac app with two tools: dictation for everything you write, and EnviousMeet for your meetings.

| | **Dictation** | **EnviousMeet** (Beta) |
|---|---|---|
| **What it does** | Press your keybind, speak, and clean text lands in the app you are using | Records your calls and in-person meetings, then gives you a transcript with who said what, your own notes and an AI summary |
| **Where it runs** | Transcription on your Mac, polish on your Mac or with your own AI key | Recording, transcript and speaker labels on your Mac, summary on your Mac or with your own AI key |
| **How you start it** | Your keybind, from any app | The menu bar, or the "Take notes on this Zoom call?" card when a call starts |
| **See more** | [How it works](#how-it-works) | [EnviousMeet](#enviousmeet) |

Both tools come in the same download. There is no account, no subscription and no paid plan, and both are open source under the GPLv3.

**Dictation.** EnviousWispr transcribes your dictation entirely on your Mac. It uses Whisper and Parakeet speech-to-text models on Apple Silicon to transcribe your voice locally, polishes the output with an optional LLM, and pastes clean text into whatever app you're working in. Transcription is sub-second; with optional AI polish, the full keybind-to-paste flow typically lands in around a second and a half.

No account required. No subscription. No audio ever leaves your Mac. Works fully offline.

It is open source under the GPLv3, actively maintained, and built to be a tool you can rely on every day.

## EnviousMeet

https://github.com/user-attachments/assets/c7626f5f-089b-42fa-b8aa-7a391684641b

### Premium meeting notes. Free, on your Mac.

EnviousMeet is a private AI notetaker inside EnviousWispr. It records your calls and the meetings you have in a room. It writes a transcript with who said what on your Mac, keeps your own notes next to it, and gives you a summary from the AI engine you choose. No bot joins the call, and nobody sees a notetaker in the participant list.

- 🤖 **No bot in your call.** EnviousMeet records your microphone and the call sound with the Mac's own audio tools, so the transcript starts from clean, first-hand audio. It works with AirPods too. Call sound needs macOS 14.2 or later.
- 🔔 **Notices the calls you already make.** When a call starts in Zoom, Microsoft Teams, FaceTime, Slack, Webex and other call apps, or in Google Meet, Zoom, Teams and more in Chrome, Safari and other browsers (on the tab you are on), a small card asks "Take notes on this Zoom call?". This needs macOS 14.2 or later and the Accessibility permission. You choose whether it asks, starts by itself, or never notices calls.
- 🗣️ **Who said what, with real names.** When the call sound has speech in it, everything your microphone hears is marked **You**. The people on the call get speaker labels, or their real names from the Zoom app, the Teams app, Google Meet, and Teams and Zoom on the web when EnviousMeet has enough evidence. It never guesses a name.
- 🔇 **Follows your mute.** Muting yourself in Zoom does not turn off your Mac's microphone. With **Leave my voice out when I'm muted** on (it is on at first) and the Accessibility permission allowed, EnviousMeet follows your mute button in the Zoom app, the Teams app and Google Meet in Chrome or Safari. When it can read your mute button and you are muted, your side chatter stays out of the recording, the transcript and the summary. A few seconds around a mute change may be kept.
- 🏢 **For the meeting in the room, too.** Put your Mac on the table. Voices that EnviousMeet can tell apart get their own numbered labels, with no call app needed.
- ✨ **AI summaries worth reading.** Pick a summary engine, and EnviousMeet can write a summary when each meeting ends or when you click **Write summary**. It asks the summary engine for key points, decisions and action items, with an owner when someone said they would do it. Type your own notes during the meeting, and the summary uses them along with the transcript.
- 🎧 **Play back any moment.** The audio stays on your Mac until you delete it. Every passage has a timestamp, and **Transcribe again** writes the transcript again from the kept audio with any transcript engine you have ready.
- 📅 **Named from your calendar** (optional). When EnviousMeet can match the meeting to a calendar event, it uses the event's title and saves who was invited. The calendar is only read, never changed.
- ⌨️ **Keep dictating.** EnviousWispr dictation keeps working while a meeting records, unless you switch on **Turn off dictation during meetings**. While Apple Intelligence writes a summary, a dictation may skip Apple Intelligence polish; the same applies when both use local Ollama, even with different models. When polish is skipped, dictation delivers the cleaned text. EG-M summaries run separately and do not pause EG-1 or S1-mini dictation polish.

**Choose where the summary is written.** The summary engine is separate from dictation's AI polish. No summary is fine too: you keep the transcript and your notes.

| Summary engine | Where the transcript, notes and meeting details go |
|---|---|
| **EG-M** (our own meeting model), **Apple Intelligence** (macOS 26), or an **Ollama model on your Mac** | They stay on your Mac. Works with no internet. |
| A **hosted Ollama** model | Sent to Ollama's servers. |
| **OpenAI**, **Gemini** or **Claude** | Sent straight to that provider under your own key. |

Summaries with Ollama need Ollama 0.12.6 or later.

**What stays on your Mac.** Meeting audio never leaves your Mac. Transcripts, speaker labels, notes and calendar details are stored on your Mac. Envious Labs never receives your meeting audio, words, people's names or calendar events. Only a cloud summary engine you choose receives the transcript, notes and meeting details.

**Recording laws differ by place.** In some places everyone in a call or a room must agree before you record. You are responsible for telling people and getting their consent where the law requires it.

To start, open EnviousWispr and click **EnviousMeet** in the sidebar. A short setup asks for the Microphone, Call sound and (optionally) Calendar permissions. See the [EnviousMeet page](https://enviouswispr.com/meetings/?utm_source=github&utm_medium=referral&utm_campaign=enviousmeet-readme) for a tour, and [Record a Meeting](https://enviouswispr.com/help/enviousmeet-record-a-meeting/) for every detail.

## Why EnviousWispr?

| | EnviousWispr | Cloud dictation services |
|---|---|---|
| **Privacy** | 100% on-device transcription | Audio uploaded to servers |
| **Speed** | Sub-second transcription, paste-on-stop | Network round-trip latency |
| **Models** | Parakeet Ultra (NVIDIA NeMo) + OpenAI Whisper (via transcribe.cpp) | Single vendor model |
| **Polish** | Optional. Fully on-device (EG-1, S1-mini by Superwhisper, Apple Intelligence, or a local Ollama model) or cloud (hosted Ollama, or OpenAI, Gemini, or Claude with your own key) | Cloud polish, included in subscription |
| **Cost** | Free. No account, no subscription | Monthly subscription |
| **Works offline** | Yes, fully functional without internet | No |

| | EnviousMeet | Cloud meeting notetakers |
|---|---|---|
| **In your call** | Nothing joins. It records on your Mac | Often a bot joins as a participant |
| **Audio** | Stays on your Mac | Usually uploaded to their servers |
| **Transcript** | Written on your Mac, works offline | Usually written in their cloud |
| **Summary** | On your Mac, or with your own AI key | Usually their own cloud model |
| **Muted side chatter** | Left out in Zoom, Teams and Google Meet when mute following is on and it can read your mute button | Depends on the service |
| **Cost** | Free. No account, no subscription | Usually a subscription or a monthly limit |
| **Code** | Open source (GPLv3) | Usually closed |

## How it works

```
Press keybind -->  Record  -->  Transcribe  -->  Polish (optional)  -->  Paste
    ~0ms          live        ~400-800ms         ~200-500ms            instant
```

1. **Press your keybind** from any app. Push-to-talk, toggle, or hands-free (double-press to lock for long-form), your choice.
2. **Speak naturally.** Silero VAD detects when you stop talking and ends recording automatically.
3. **On-device transcription.** Choose Parakeet Ultra (fastest, 25 European languages) or Whisper (99+ languages, with automatic language detection).
4. **AI polish** (optional). Clean up grammar, punctuation, and formatting. Runs fully on-device with EG-1 (our own custom model), S1-mini by Superwhisper, Apple Intelligence (macOS 26+), or a local Ollama model, or in the cloud via a hosted Ollama model or OpenAI, Gemini, or Claude with your own API key.
5. **Text lands in your clipboard** and optionally auto-pastes into the active app.

> See the full interactive pipeline demo at [enviouswispr.com/how-it-works](https://enviouswispr.com/how-it-works)

## Reliability is a feature

Dictation is only useful if you can trust it mid-sentence, every time. EnviousWispr keeps the critical path (record, transcribe, paste) deliberately separate from every optional enhancement, so a hiccup in a "nice to have" can never swallow your words. When an optional step cannot run, you simply get your raw transcribed text instead of an error.

| What we hardened | What it means for you |
|---|---|
| **Delivery survives non-critical failures** | If saving to your history cannot complete (full disk, permissions), your dictation is still pasted. The save is best-effort and never blocks delivery. |
| **Paste that actually lands** | A multi-step delivery path tries the fastest reliable method first and falls back automatically, so text lands even in apps that resist the usual paste (Word, Excel, Pages, Numbers, and more). |
| **Onboarding that won't leave you half-set-up** | Setup won't let you start until Accessibility is granted, and it re-checks if you later revoke permission. |
| **Clear answers when AI polish has a problem** | If a cloud or local model fails (OpenAI, Gemini, Ollama), you get a specific, plain-language message, and your raw text still arrives. |
| **Deterministic cleanup before AI** | For English, numbers, dates, and money are formatted by a fixed, predictable step, even when AI polish is off or unavailable. |
| **No silent freeze after idle** | The speech engine runs inside EnviousWispr itself, not in a separate helper macOS could shut down behind its back. A press after a long idle no longer stalls for a few seconds with nothing on screen; if the model was unloaded by your idle setting, the pill says it is getting dictation ready. |
| **Privacy-safe diagnostics** | Crash reports carry counts and context, never your dictations, transcripts or audio, and are redacted before they are sent. |
| **Hardened releases** | Every build is signed, notarized, and Gatekeeper-checked before it ships. |

## Supported Models

| Model | Best for | Languages | Disk space | Runs on |
|---|---|---|---|---|
| **Parakeet Ultra** | Fastest dictation (default) | 25 European languages | ~630 MB | Apple Neural Engine |
| **Whisper** (Whisper Large v3 Turbo) | Broadest language coverage and automatic language detection | 99+ languages | ~0.9 GB | Apple GPU |

Both models run entirely on-device on Apple Silicon. Parakeet runs on the Apple Neural Engine through Core ML, which is what makes the default engine near-instant; Whisper runs on the GPU through transcribe.cpp (Metal) for broad-language accuracy. Models are downloaded separately and stored on your Mac.

## On-device AI polish

Transcription gets your words down. AI polish cleans them up: it drops filler, fixes grammar and punctuation, and structures rambling speech into readable text. This step is optional, and by default it never leaves your Mac.

| Polish engine | What it is | Runs on | Extra download |
|---|---|---|---|
| **EG-1** (recommended) | Our own model, custom fine-tuned for dictation cleanup, in three sizes (EG-1, EG-1 Mini, EG-1 Micro) | On-device, macOS 14+ | 805 MB to 4.7 GB (optional) |
| **S1-mini** by Superwhisper | A small open model for dictation cleanup, happiest in English, with Tone, Structure, and Context writing style settings | On-device, macOS 14+ | ~484 MB (optional) |
| **Apple Intelligence** | Apple's on-device model, no extra download | On-device, macOS 26+ | none |
| **Ollama** | Use a model on your Mac or one hosted by Ollama | On-device or Ollama's servers | varies for local models; none for hosted |
| **OpenAI / Gemini / Claude** | Bring-your-own-key cloud polish, text only | Cloud (your key) | none |

**EG-1** is our own AI model, fine-tuned specifically for dictation cleanup and optimized for Apple Silicon. It runs entirely on your Mac with no internet required, and it closes the gaps a general on-device model leaves: reliably turning a spoken list into a real list, splitting a wall of speech into clean paragraphs, and keeping only the corrected version when you fix yourself mid-sentence. Because it is our own model rather than Apple's, it works across the full supported range (macOS 14 and later), not just macOS 26. EG-1 is distributed under its own model license, not the GPLv3 that covers the app code (see [License](#license)).

See [Proof & Benchmarks](#proof--benchmarks) for how EG-1 performs on our dictation-cleanup benchmark.

## Features

- 🗓️ **EnviousMeet (Beta)**: private AI meeting notes for calls and in-person meetings, with no bot in your call. Who said what, your own notes, AI summaries, playback and mute following. See [EnviousMeet](#enviousmeet)
- 🎙️ **Dual ASR engines** with [Parakeet Ultra](https://github.com/FluidInference/FluidAudio) (NVIDIA NeMo) and OpenAI Whisper on [transcribe.cpp](https://github.com/saurabhav88/transcribe.cpp)
- 👀 **Live Preview**: watch your words appear in the recording pill while you speak, so you can see it is working without waiting for the paste. On by default, switchable off, and it never changes the text you get. A Mac that cannot run it behaves as though it were off
- ↩️ **Escape Recovery**: hit your cancel keybind by mistake and get the dictation back. On by default: a keybind cancel keeps the text for 24 hours instead of discarding it, and you can switch that off. The Cancel button in the recording pill still discards on the spot, so you keep one way to mean it. Only the text is kept, never the audio
- ✨ **AI polish that respects your words**: strips filler words and false starts, fixes grammar and punctuation, formats numbers, dates, and URLs, and honors your custom vocabulary, all in your spoken language (never translated or rewritten)
- 🔒 **Polish that can stay private**: run it fully on-device with EG-1 (our own custom model), S1-mini by Superwhisper, Apple Intelligence (macOS 26+), or a local Ollama model, or in the cloud via a hosted Ollama model or OpenAI, Google Gemini, or Claude with your own API key
- ✂️ **Snippets**: say a keyword and a short phrase, and the text you saved is pasted word for word, with any requested date, time or clipboard fill-ins filled in, never polished. An email address, a sign-off, a link you send every week
- 📁 **Transcribe a File**: turn one audio or video file you already have (m4a, mp3, wav, aiff, caf, mp4, mov or flac) into clean text. When a recording has more than one voice and the app can separate the voices and match the words to them, the transcript comes back as speaker turns. The audio and the speaker detection stay on your Mac; cleanup follows the polisher you pick
- 🌍 **Multilingual with automatic language detection**: speak in any supported language and EnviousWispr detects it, then offers to lock it in for faster, more accurate transcription
- 😀 **Speak an emoji**: say the emoji's name followed by "emoji" (like "thumbs up emoji") and the glyph drops right in
- ✋ **Voice Activity Detection** via Silero VAD that stops recording automatically when you stop talking
- 📚 **Custom vocabulary and vocabulary packs** for names, brands, and technical terms the ASR might miss, plus one-tap import of names from your Contacts (which never leave your Mac)
- 🧠 **Self-Learning Dictionary**: correct a dictation and EnviousWispr detects the change and adds the intended term to your dictionary
- 📋 **Paste Last Dictation**: ⌃⌘V pastes your most recent dictation wherever your cursor is and ⌃⌘C copies it, both changeable in Keybinds
- 🔇 **Media while you dictate**: choose whether your music and videos continue, lower, mute or pause while you talk
- 🌍 **English, German, Spanish and French interface**: choose the app's language in App Settings > Appearance
- 💬 **Send Feedback**: tell us what works from inside the app, and it may suggest help articles that answer your question before you send
- 🛡️ **Privacy controls**: choose whether to share usage metrics and crash reports in App Settings > Privacy
- ➕ **Quick Add**: highlight a misheard word anywhere on macOS and save the right spelling to your dictionary with a keyboard shortcut or from the menu bar, without opening Settings
- 🎨 **Your choice of recording pill**: pick the recording indicator design you like in Dictation Settings > Recording Pill, and try a practice dictation before setup ends
- ⌨️ **Global keybind** with push-to-talk, toggle, and hands-free modes (double-press to lock for long-form dictation)
- 📋 **Auto-paste** directly into the active app, or just copy to clipboard
- 🕘 **History** for browsing, searching, and reviewing past dictations, transcripts and meetings, with All, Dictations, Transcripts and Meetings tabs (A, D, T and M) above the list
- 🔎 **Settings search**: type in the Settings sidebar, or press ⌘F, to jump straight to any setting
- 🧭 **Menu bar native** with minimal footprint
- 🔄 **Auto-updates** via Sparkle

## Recent improvements

Highlights from the latest release (**v2.6.3**):

- **Introducing "Record and translate".** Speak in one language and paste in another, in any of 100 languages. Set your key in Settings > Keybinds. It works with Claude, OpenAI, Gemini or an Ollama cloud model in AI Polish. (v2.6.3)
- **Introducing "EG-M".** A dedicated, custom-tuned local model for high-quality call summaries. It is now the main summary model in EnviousMeet on Macs with 16 GB or more memory. (v2.6.3)
- **Introducing subtitle export.** Turn transcribed files and meetings into SRT or WebVTT subtitles for your videos. In History, open the transcript or meeting, then choose More > Export subtitles. (v2.6.3)
- **Dictate into remote desktops.** Paste your dictations into remote desktops and virtual machines. Apple Screen Sharing can paste for you when its Shared Clipboard is on. For other apps, try Remote desktop paste in Settings > Dictation Settings > Clipboard. (v2.6.3)
- **Your words, without the AI rewrite.** Keep your own wording when you need it. A second record key skips AI Polish for that one dictation, and basic cleanup still runs. Set it up in Settings > Keybinds. (v2.6.3)
- **Redesigned Dictionary Page.** The dictionary page got a facelift to match the improvements in the rest of the application. (v2.6.3)
- **New import and export options.** We now support CSV for importing and exporting custom words in the dictionary. (v2.6.3)
- **Spoken punctuation in Polish, Russian and Portuguese.** Say the start word, then a comma, period or other mark, in three more languages. You can turn this feature on in Settings > Dictation Settings > Engine > Spoken punctuation. (v2.6.3)
- **Manually Add Words to Self-Learning Dictionary.** Forgot to fix a word before hitting Enter? You can now highlight the misspelling and add it directly to the dictionary as part of the Self-Learning system. (v2.6.3)
- **Works with Sticky Keys.** Use macOS Sticky Keys? One tap of Option or Control can now start and stop recording. Turn it on in Settings > Keybinds, with Recording mode set to Toggle. (v2.6.3)
- **A steadier, more helpful app.** Fewer freezes, step-by-step help when a permission stops your dictation key, clearer Apple Intelligence notices, and Live Preview now asks macOS to keep your downloaded languages. (v2.6.3)

See [GitHub Releases](https://github.com/saurabhav88/EnviousWispr/releases) for earlier versions and full release notes.

## Requirements

- macOS 14 (Sonoma) or later
- Apple Silicon (M1 or newer)
- For EnviousMeet to record the call sound and notice when a call starts: macOS 14.2 or later. On macOS 14.0 and 14.1, EnviousMeet records your microphone only.

Core dictation works across the full supported range, and so does EG-1, our own on-device polish model. The built-in Apple Intelligence polish option requires macOS 26 or later; on earlier versions dictation works normally and you can use EG-1, Ollama, or a cloud key for polish instead.

## Building from Source

```bash
git clone https://github.com/saurabhav88/EnviousWispr.git
cd EnviousWispr
swift build            # compiles the Swift packages (dependencies resolve via SPM)
```

The runnable `.app` is assembled by the Xcode build engine via Tuist, not by `swift build`. Use `./scripts/build-dev-app.sh` for a local dev build, or the release path below. First build takes several minutes as ML models compile.

For a distributable `.app` bundle and DMG:

```bash
./scripts/build-release-dmg.sh <version>
```

The release build runs on the Xcode engine via Tuist, so it requires full Xcode (26+) plus mise and Tuist; set `CODESIGN_IDENTITY` to sign. Running the app itself requires macOS 14+.

## Architecture

The app follows a pipeline state machine: **idle --> recording --> transcribing --> polishing --> complete**.

Key design choices:
- **Swift 6 strict concurrency** with full actor isolation
- **Dual pipeline architecture** with deliberately separate Parakeet and Whisper backends (isolation is a feature, not tech debt)
- **Heart & Limbs pattern** where the critical path (audio, ASR, paste) never fails, and features (polish, custom words, filler removal) degrade gracefully
- **Local-first** with LLM polish as an opt-in enhancement using your own keys
- **Dictation comes first**: EnviousMeet records alongside dictation and is designed never to slow it down

## Contributing

Contributions are welcome. EnviousWispr is open source under the GPLv3. Please open an issue to discuss significant changes before submitting a PR.

This project uses conventional commits: `feat(scope):`, `fix(scope):`, `refactor(scope):`.

## Privacy

EnviousWispr is built on a simple principle: **your voice is yours.**

- Audio is processed locally and is not uploaded. Local recovery can temporarily retain audio.
- LLM polish (if enabled) can run entirely on your Mac with EG-1 (our own model), Apple Intelligence, or a local Ollama model, so the polish step makes no network call. If you pick OpenAI, Gemini, or Claude, only text is sent (your transcript plus the polish instructions) using your own API key. If you pick a hosted Ollama model, the same text is sent to Ollama using your Ollama sign-in. Audio is never sent.
- EnviousMeet keeps meeting audio, transcripts, notes and summaries on your Mac. Meeting audio is never uploaded. A summary is written on your Mac with EG-M, Apple Intelligence, or a local Ollama model unless you choose a cloud summary engine; then the transcript, your notes, any optional **About you** details you added, and the meeting details go straight to that provider under your own key (or to Ollama for a hosted Ollama model). If you leave **Your name** blank, a cloud summary can still include your name from the matched calendar invite or, if that gives none, from your macOS account.
- Anonymous product analytics (PostHog) and crash reporting (Sentry) are on by default, and each can be turned off in App Settings > Privacy. A crash-reporting change applies after the app restarts.
- Crash reports exclude dictated text and audio. Technical context and identifiers are described in [What Data Is Collected](https://enviouswispr.com/help/what-data-is-collected/).

## Connect

- **Website:** [enviouswispr.com](https://enviouswispr.com)
- **X:** [@EnviousLabs](https://x.com/EnviousLabs)
- **Email:** hello@enviouswispr.com

Built by [Envious Labs](https://enviouslabs.co)

## License

EnviousWispr is open source under the [GNU General Public License v3](LICENSE) (GPLv3), an OSI-approved license. You can read, build, modify, and redistribute the code under the terms of the GPL, including for commercial purposes; distributed derivative works must also be licensed under the GPLv3 with their source available.

Copyright (C) 2024-2026 Envious Labs LLC.

**The EG-1 model is not open source.** The GPLv3 covers the EnviousWispr application code only. EG-1's model weights are not part of this repository; they download separately and are distributed under the [EG-1 Community Model License](EG-1-MODEL-LICENSE.txt). You are free to download and use EG-1 within EnviousWispr, but you may not redistribute, re-host, mirror, or bundle the model into other products, or use the model, or outputs generated by it at scale, to train, fine-tune, or distill another model intended for commercial distribution. EG-1 is a fine-tuned derivative of Qwen3-4B-Instruct-2507 (Apache-2.0); this license applies to the fine-tuned weights.

**The EG-M meeting summary model is licensed under Apache-2.0.** EG-M combines Google's Gemma 4 12B It (Unsloth IQ4_XS GGUF) with Envious Labs LLC's `egm-12b-biz-dpo-v2` adapter under the Apache License 2.0 (see `THIRD-PARTY-NOTICES.txt`).

The EnviousWispr name and logo are trademarks of Envious Labs and are not covered by the GPL.
