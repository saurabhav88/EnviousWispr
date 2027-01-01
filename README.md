<p align="center">
  <img src="assets/readme/icon.svg" width="104" alt="EnviousWispr icon" />
</p>

<h1 align="center">EnviousWispr</h1>

<p align="center">
  <strong>Talk naturally. Capture perfectly.</strong><br/>
  A free, open-source macOS app for on-device AI dictation and bot-free meeting notes.<br/>
  Built for Apple Silicon. No account, no subscription, and your voice never leaves your Mac.
</p>

<p align="center">
  <a href="https://github.com/saurabhav88/EnviousWispr/releases/latest"><img src="https://img.shields.io/github/v/release/saurabhav88/EnviousWispr?style=flat-square&label=latest&color=7c3aed" alt="Latest Release" /></a>
  <a href="https://formulae.brew.sh/cask/enviouswispr"><img src="https://img.shields.io/badge/homebrew-cask-FBB040?style=flat-square&logo=homebrew&logoColor=black" alt="Homebrew Cask" /></a>
  <a href="https://enviouswispr.com/download?source=github_readme&utm_source=github&utm_medium=referral&utm_campaign=enviouswispr-evergreen-readme"><img src="https://img.shields.io/badge/download-DMG-black?style=flat-square" alt="Download DMG" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPLv3-7c3aed?style=flat-square" alt="License GPLv3" /></a>
  <a href="https://enviouswispr.com"><img src="https://img.shields.io/badge/web-enviouswispr.com-7c3aed?style=flat-square" alt="Website" /></a>
  <a href="https://x.com/EnviousLabs"><img src="https://img.shields.io/badge/follow-@EnviousLabs-black?style=flat-square&logo=x" alt="Follow on X" /></a>
</p>

<p align="center">
  <a href="#quick-start">Install</a> ·
  <a href="#proof--benchmarks">Proof</a> ·
  <a href="#enviousmeet">EnviousMeet</a> ·
  <a href="#how-it-works">How It Works</a> ·
  <a href="#features">Features</a> ·
  <a href="#building-from-source">Build</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="#license">License</a>
</p>

---

https://github.com/user-attachments/assets/9c89a06d-ee9c-41ce-8c99-2bf1f0bed356

*The narration is an AI version of founder Saurabh Vaish's own voice. In the GitHub mobile app? Watch the [80-second feature film](https://enviouswispr.com/film/enviouswispr-features.mp4) or explore the [interactive feature demos](https://enviouswispr.com/features/).*

## Quick Start

**Requirements:** macOS 14+ on Apple Silicon (M1+). EnviousMeet call audio and call detection require macOS 14.2+ (14.0 and 14.1 record microphone only).

Install from official [Homebrew](https://formulae.brew.sh/cask/enviouswispr):

```bash
brew install --cask enviouswispr
```

Or download [EnviousWispr.dmg](https://enviouswispr.com/download?source=github_readme&utm_source=github&utm_medium=referral&utm_campaign=enviouswispr-evergreen-readme), drag to Applications, grant **Microphone** and **Accessibility** permissions (plus **Automation** on paste fallback), set a keybind, and start talking.

- **Meetings:** click **EnviousMeet** in the sidebar for setup, then start from the menu bar or let it offer when a call begins.
- **AI polish:** built-in on-device cleanup with **EG-1** (our custom dictation-cleanup models), **Apple Intelligence**, or local **Ollama**, or bring your own **OpenAI**, **Gemini**, or **Claude** key ([How it works](#how-it-works), [Privacy](#privacy)).
- **Also on Android:** free on-device dictation with **Parakeet Ultra**, **Cohere Small**, **EG-1 Micro** AI polish, **Self-Learning Dictionary**, and **Snippets** right alongside the keyboard you already use on [Google Play](https://play.google.com/store/apps/details?id=com.envi.wispr) ([EnviousWispr for Android](https://enviouswispr.com/android/), Android 13+, 64-bit ARM, 6 GB+ memory; source at [EnviousWispr-Android](https://github.com/Envious-Labs-LLC/EnviousWispr-Android)).
- **Also on Windows 11:** free on-device dictation with **Parakeet Ultra**, **Cohere** and **Whisper**, plus **EG-1** AI polish ([EnviousWispr for Windows](https://enviouswispr.com/windows/), 64-bit Intel or AMD; source at [enviouswispr-windows](https://github.com/Envious-Labs-LLC/enviouswispr-windows)).
- **iPhone (pre-release):** active development in [EnviousWispr-iOS](https://github.com/Envious-Labs-LLC/EnviousWispr-iOS) (early Simulator-tested iPhone keyboard; not yet on the App Store).

## Proof & Benchmarks

- **Independent 7-app review ([Mostly Mac on YouTube](https://www.youtube.com/watch?v=tkV_A_6HFRQ&t=385s)):** Testing seven Mac dictation apps with identical passages on an M2 MacBook Pro, Mostly Mac ranked EnviousWispr **joint #1 overall at 8.5/10** (10/10 value, 8/10 accuracy, 7/10 features), tied with FluidVoice and ahead of paid WisprFlow (7.5/10 overall; 9/10 accuracy), and found it was the only app to get dictated app names right.
- **Press & creator picks:** Recommended as *"the best dictation app, period"* in [SlashGear's roundup of 14 free Mac apps](https://www.slashgear.com/2307518/free-apps-add-helpful-features-to-mac/), featured first in Arthur Brs's *[15 Mac Apps I Can't Live Without](https://www.youtube.com/watch?v=NiPDCmpLn-k&t=34s)*, and covered in German Apple press ([ifun.de](https://www.ifun.de/enviouswispr-kostenlose-mac-app-bringt-lokale-diktate-mit-ki-korrektur-283196/), [Apfeltalk](https://www.apfeltalk.de/magazin/ki/enviouswispr-kostenlose-wispr-flow-alternative-fuer-lokale-diktate-auf-dem-mac/)).
- **Public dictation-cleanup benchmark ([Interactive results](https://enviouswispr.com/benchmarks/) | [Open-grader benchmark repo](https://github.com/saurabhav88/dictation-cleanup-benchmark)):** On 1,462 English dictations, our custom on-device models lead the board: **EG-1 (96.8%)** and **EG-1 Mini (95.6%)** beat FluidVoice (92.7% / 91.2%), Superwhisper (86.8%), OpenWhispr (85.0%), VoiceInk (81.3%), Hex (78.6%), and Spokenly (76.9%), while **EG-1 Micro (92.4%)** also outperformed Fluid 1.1 Splash, Superwhisper, OpenWhispr, VoiceInk, Hex, and Spokenly. The benchmark also reports a separate test of 2,666 dictations in 10 other languages.
- **Open-source app, free custom model:** The app (dictation and EnviousMeet) is **open source under [GPLv3](LICENSE)**, while **EG-1** is our own free on-device model downloaded separately under the [EG-1 Community Model License](EG-1-MODEL-LICENSE.txt) (see [License](#license) for full terms).

## Two Tools, One App

| | **Dictation** | **EnviousMeet** (Beta) |
|---|---|---|
| **What it does** | Speak via keybind; clean text lands in your active app | Records calls and in-room meetings with speaker transcript, notes, and AI summary |
| **Where it runs** | On-device transcription and local EG-1 AI polish (or BYOK cloud polish; [Privacy](#privacy)) | On-device capture, transcript, and speaker labels; local EG-M or BYOK cloud summary |
| **Vs. cloud apps** | Sub-second transcription, offline with local models, no subscription, local audio | No bot joins your call, local audio, offline with local models |

## EnviousMeet

https://github.com/user-attachments/assets/656266af-c2be-476c-963b-f97db8552888

*The narration is an AI version of founder Saurabh Vaish's own voice. In the GitHub mobile app? Watch the [EnviousMeet film](https://enviouswispr.com/film/enviousmeet-tour.mp4) or visit the [EnviousMeet page](https://enviouswispr.com/meetings/?utm_source=github&utm_medium=referral&utm_campaign=enviousmeet-readme).*

Private meeting notes on your Mac with no bot in the participant list:

- **First-hand audio, AirPods included:** captures mic and call sound on macOS 14.2+, offering to start on Zoom, Teams, FaceTime, Slack, Webex, or active-tab browser calls (with Accessibility).
- **Speaker names & mute following:** marks your mic **You** on calls with speech in call audio, reads real participant names in supported Zoom, Teams, and Google Meet sessions when evidence suffices (never guessing), and numbers separate voices in-room. With **Leave my voice out when I'm muted** enabled, omits muted side chatter in the Zoom and Teams apps and in Google Meet on Chrome or Safari when Accessibility can read your mute button (a few seconds around a mute change may still be kept).
- **Local or BYOK summaries:** summarize on-device with **EG-M**, **Apple Intelligence** (macOS 26+), or **local Ollama** (0.12.6+), or via **hosted Ollama** with your Ollama sign-in, or **OpenAI**, **Gemini**, or **Claude** under your key (OpenAI also with your ChatGPT Plus or Pro plan).
- **Playback & calendar titles:** replay timestamped audio, re-run **Transcribe again**, read optional Calendar titles, and keep dictating during meetings.
- **Your notes app:** send meeting notes to **Obsidian**, **Notion**, or **Apple Notes** straight from your Mac, and never through Envious Labs. Notion stores them on its servers, and synced vaults and iCloud Notes sync as usual.

Recording laws vary; get participant consent where required. Guide: [Record a Meeting](https://enviouswispr.com/help/enviousmeet-record-a-meeting/).

## How it works

```
Press keybind --> Record --> Transcribe --> Clean up --> AI Polish --> Paste
    ~0ms           live      ~400-800ms     instant      ~200-500ms   instant
```

1. **Trigger anywhere:** push-to-talk, toggle, or hands-free lock (double-press), with optional Silero VAD auto-stop and silence trimming before batch transcription.
2. **Transcribe on-device:** Parakeet Ultra (fastest, 25 European languages), Cohere Large or Cohere Small (14 languages), or Whisper (99+ languages, with automatic language detection).
3. **Clean up locally:** expands spoken snippets, applies custom words, removes filler words, converts spoken emoji, and formats English numbers, dates, and times using your cleanup settings, even when AI polish is off.
4. **Polish with AI:** resolves mid-sentence self-corrections and false starts, fixes grammar and punctuation, and formats spoken lists in your spoken language while treating dictation as text rather than commands; output checks can reject empty, repetitive, or unusually long results and fall back to the last successful cleaned text.
5. **Paste reliably:** multi-step paste fallback into your active app, or clipboard copy.

### Speech recognition engines (100% on-device)

| Model | Best for | Languages | Disk space | Runs on |
|---|---|---|---|---|
| **Parakeet Ultra** | Fastest dictation (default) | 25 European languages | ~630 MB | Apple Neural Engine (Core ML) |
| **Cohere Large** | The larger of the two Cohere models | 14 languages | ~1.4 GB | Apple GPU (`transcribe.cpp` Metal) |
| **Cohere Small** | Smallest download | 14 languages | ~386 MB | Apple GPU (`transcribe.cpp` Metal) |
| **Whisper** (Whisper Large v3 Turbo) | Broadest language coverage and automatic language detection | 99+ languages | ~0.9 GB | Apple GPU (`transcribe.cpp` Metal) |

### AI polish engines

| Polish engine | What it is | Where it runs | Extra download |
|---|---|---|---|
| **EG-1** (recommended) | Our custom dictation-cleanup models (EG-1, Mini, Micro) | On-device, macOS 14+ | 805 MB to 4.7 GB |
| **S1-mini** by Superwhisper | Compact open cleanup model with Tone/Structure/Context | On-device, macOS 14+ | ~484 MB |
| **Apple Intelligence** | Built-in Foundation Models | On-device, macOS 26+ | none |
| **Ollama** | Downloaded local model or hosted Ollama model | On-device or Ollama's servers | varies (local); none (hosted) |
| **OpenAI / Gemini / Claude** | Direct bring-your-own-key cloud cleanup, or your ChatGPT Plus or Pro plan for OpenAI (text only, no EnviousWispr markup; provider charges may apply) | Cloud (your API key, or ChatGPT sign-in for OpenAI) | none |

## Features

- **Live Preview:** live words in the recording pill as you speak, without altering the final transcript.
- **Self-Learning Dictionary & Quick Add:** learns post-paste edits, imports Contacts or rival dictionaries (plus CSV), and saves highlighted words via shortcut.
- **Names from your screen:** matches the spelling of people, companies, file names and code names visible in supported apps (English, with AI polish on).
- **Snippets:** speak a trigger phrase to paste saved text verbatim with date, time, or clipboard fill-ins.
- **Record and Translate:** speak in one language and paste in another across 100 languages (with Claude, OpenAI, Gemini, or an Ollama cloud model).
- **Transcribe a File & Subtitles:** transcribe local audio/video files (or via macOS Share menu) with speaker turns, video playback beside the text, and SRT/WebVTT export.
- **Meeting notes in your notes app:** send EnviousMeet notes to Obsidian, Notion, or Apple Notes.
- **Fast Bluetooth Mode:** a shorter wait to start dictating with a supported Bluetooth headset (macOS 26+, off by default).
- **Escape Recovery & Paste Last:** recover accidental keybind cancels for 24 hours (text only) and re-paste (`⌃⌘V`) or re-copy (`⌃⌘C`) your last dictation.
- **Smart formatting & emoji:** formats English numbers, dates, currency, and `"thumbs up emoji"` phrases (with optional British spelling), plus spoken links, emails, and punctuation commands across supported languages.
- **Searchable History:** browse dictations, transcripts, and meetings with audio playback and export.
- **Remote desktops & Sticky Keys:** paste into Apple Screen Sharing and VMs, or toggle recording with one modifier tap under Sticky Keys.
- **Localized UI:** English, German, Spanish, and French.

## Recent improvements

<details>
<summary>What's new in v2.6.5 (7 highlights)</summary>

- **Introducing "Screen Awareness".** We can now match the spelling of multiple names, file names and code visible in supported applications. It’s powered by a new set of small local classifiers + screen reading. Built with a very small memory footprint (under 60 MB) and processing usually adds less than 30 ms. This reduces the need to teach EnviousWispr custom words. (v2.6.5)
- **Integrations with Obsidian/Notion/Apple Notes.** Send EnviousMeet notes straight to Obsidian, Notion, or Apple Notes. Set it up in EnviousMeet > Note Apps. Turn on automatic sending with calendar access if you want client meeting information included. Envious Labs never receives your notes. (v2.6.5)
- **Introducing "Fast Bluetooth Mode".** When using Bluetooth, voice capture feels as good as speaking into your mic. Addressed the lag, music playback and more. Still experimental but so far results look strong. Under microphone settings (macOS 26 and later). (v2.6.5)
- **Video Playback available in Transcribe a File.** You can now see the video itself alongside the transcription. We’ve synced the video and transcription so you can jump around. Video file needs to be locally on your Mac for this to work. (v2.6.5)
- **New Self Learning Engine.** One small model inside the app now handles your learned words for every polish choice. After you update, EnviousWispr removes the older dictionary downloads to free space on your Mac. This is up to about 800 MB in storage savings. (v2.6.5)
- **Fixed bug with email addresses.** Dictating emails works again. (v2.6.5)
- **Casual Mode Improvements.** You can dictate back to back messages in casual mode and the punctuation is added automatically to the previous sentence. (v2.6.5)

</details>

See [GitHub Releases](https://github.com/saurabhav88/EnviousWispr/releases) for earlier versions and full release notes.

## Building from Source

```bash
git clone https://github.com/saurabhav88/EnviousWispr.git
cd EnviousWispr
swift build            # compiles Swift packages via SPM
```

The runnable `.app` is assembled by Xcode via Tuist, not `swift build`. Use `./scripts/build-dev-app.sh` for a local dev build, or `./scripts/build-release-dmg.sh <version>` for a signed release `.app` and DMG (requires Apple Silicon, full Xcode 26+, mise, Tuist, and `CODESIGN_IDENTITY` to sign; running the app requires macOS 14+).

### Architecture & Contributing

- **State machine:** `idle --> recording --> transcribing --> polishing --> complete`, built with **Swift 6 strict concurrency** and full actor isolation.
- **Heart & Limbs isolation:** the critical path (audio, ASR, paste) is isolated from optional limbs (polish, custom words, history saves, EnviousMeet) so optional failures degrade gracefully without losing your words, with separate Parakeet, Cohere and Whisper backends.
- **Contributing:** PRs welcome under GPLv3. Open an issue first for larger changes, and use conventional commits (`feat(scope):`, `fix(scope):`, `refactor(scope):`).

## Privacy

EnviousWispr is built on one rule: **your voice is yours.**

- **Audio stays on your Mac:** dictation and meeting audio are processed locally and never uploaded (local crash recovery can temporarily retain audio on disk).
- **Dictation polish:** runs with zero network calls when using **EG-1**, **S1-mini**, **Apple Intelligence**, or a **local Ollama model**. Choosing **OpenAI**, **Gemini**, or **Claude** sends text (transcript plus polish instructions, never audio) directly to that provider under your own API key (or, for OpenAI, your ChatGPT sign-in); choosing a **hosted Ollama** model sends that text to Ollama under your Ollama sign-in.
- **EnviousMeet summaries:** transcripts, speaker labels, notes, and local summaries (**EG-M**, **Apple Intelligence**, or **local Ollama**) stay on your Mac unless you send a note, or turn on automatic sending, to a notes app you set up (Obsidian, Notion, or Apple Notes). Choosing a cloud summary engine sends the transcript, your notes, optional **About you** details, and meeting details straight to that provider under your key (or your ChatGPT sign-in for OpenAI), or to Ollama for hosted Ollama. If **Your name** is blank, a cloud summary can still include your name from a matched calendar invite or your macOS account.
- **Telemetry controls:** anonymous usage analytics (PostHog) and redacted crash reports (Sentry, excluding dictated text and audio) are on by default and can each be turned off in **App Settings > Privacy** (crash-reporting changes apply after restart). Full details: [Why Offline?](https://enviouswispr.com/why-offline/) and [What Data Is Collected](https://enviouswispr.com/help/what-data-is-collected/).

## License

EnviousWispr is open source under the [GNU General Public License v3](LICENSE) (GPLv3), an OSI-approved license. You can read, build, modify, and redistribute the code under the terms of the GPL, including for commercial purposes; distributed derivative works must also be licensed under the GPLv3 with their source available. Copyright (C) 2024-2026 Envious Labs LLC.

**The EG-1 model is not open source.** The GPLv3 covers the EnviousWispr application code only. EG-1's model weights are not part of this repository; they download separately and are distributed under the [EG-1 Community Model License](EG-1-MODEL-LICENSE.txt). You are free to download and use EG-1 within EnviousWispr, and for personal, research, or benchmarking use, but you may not redistribute, re-host, mirror, or bundle the model into other products, or use the model, or outputs generated by it at scale, to train, fine-tune, or distill another model intended for commercial distribution. EG-1, EG-1 Mini and EG-1 Micro are fine-tuned versions of Alibaba Cloud's Qwen3.5-4B, Qwen3.5-2B and Qwen3.5-0.8B (Apache-2.0), respectively. Earlier Mac versions of EG-1, through EnviousWispr v2.6.0, used Qwen3-4B-Instruct-2507 (Apache-2.0). The EG-1 Community Model License applies to the fine-tuned weights.

**The EG-M meeting summary model is licensed under Apache-2.0.** EG-M combines Google's Gemma 4 12B It (Unsloth IQ4_XS GGUF) with Envious Labs LLC's `egm-12b-biz-dpo-v2` adapter under the Apache License 2.0 (see [`THIRD-PARTY-NOTICES.txt`](THIRD-PARTY-NOTICES.txt)).

The EnviousWispr name and logo are trademarks of Envious Labs and are not covered by the GPL.

---

<p align="center">
  Built by <a href="https://enviouslabs.co">Envious Labs</a> ·
  <a href="https://enviouswispr.com">Website</a> ·
  <a href="https://enviouswispr.com/features/">Features</a> ·
  <a href="https://enviouswispr.com/meetings/">EnviousMeet</a> ·
  <a href="https://enviouswispr.com/android/">Android</a> ·
  <a href="https://enviouswispr.com/compare/">Compare</a> ·
  <a href="https://enviouswispr.com/help/">Help</a> ·
  <a href="https://x.com/EnviousLabs">@EnviousLabs</a> ·
  <a href="mailto:hello@enviouswispr.com">hello@enviouswispr.com</a>
</p>
