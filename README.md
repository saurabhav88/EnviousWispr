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
| **Polish** | Optional. Fully on-device (EG-1, S1-mini by Superwhisper, Apple Intelligence, Ollama) or bring-your-own-key cloud (OpenAI, Gemini, Claude) | Cloud polish, included in subscription |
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
4. **AI polish** (optional). Clean up grammar, punctuation, and formatting. Runs fully on-device with EG-1 (our own custom model), S1-mini by Superwhisper, Apple Intelligence (macOS 26+), or Ollama, or in the cloud via OpenAI, Gemini, or Claude with your own API key.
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

On our own benchmark of 1,890 real dictation-cleanup cases, EG-1 passed 93.7%, ahead of both GPT-5.4-mini (83.8%) and Gemini 3.5 Flash (92.6%) on the same cases with the same judge. This is our own benchmark, not an independent review. The eval harness and the exact prompts are public in [`scripts/eval/`](scripts/eval/) so you can inspect or rerun them; the test cases are personal dictations and stay private.

## Features

- 🗓️ **EnviousMeet (Beta)**: private AI meeting notes for calls and in-person meetings, with no bot in your call. Who said what, your own notes, AI summaries, playback and mute following. See [EnviousMeet](#enviousmeet)
- 🎙️ **Dual ASR engines** with [Parakeet Ultra](https://github.com/FluidInference/FluidAudio) (NVIDIA NeMo) and OpenAI Whisper on [transcribe.cpp](https://github.com/saurabhav88/transcribe.cpp)
- 👀 **Live Preview**: watch your words appear in the recording pill while you speak, so you can see it is working without waiting for the paste. On by default, switchable off, and it never changes the text you get. A Mac that cannot run it behaves as though it were off
- ↩️ **Escape Recovery**: hit your cancel keybind by mistake and get the dictation back. On by default: a keybind cancel keeps the text for 24 hours instead of discarding it, and you can switch that off. The Cancel button in the recording pill still discards on the spot, so you keep one way to mean it. Only the text is kept, never the audio
- ✨ **AI polish that respects your words**: strips filler words and false starts, fixes grammar and punctuation, formats numbers, dates, and URLs, and honors your custom vocabulary, all in your spoken language (never translated or rewritten)
- 🔒 **Polish that can stay private**: run it fully on-device with EG-1 (our own custom model), S1-mini by Superwhisper, Apple Intelligence (macOS 26+), or Ollama, or in the cloud via OpenAI, Google Gemini, or Claude with your own API key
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

EnviousWispr ships often. A few of the user-facing improvements from recent releases:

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
- **Now in French and Spanish.** The EnviousWispr app is now available in French and Spanish, natively. Choose Français or Español in Settings > App Settings > Appearance > Language, then relaunch to apply. (v2.6.2)
- **Better audio exporting capabilities.** Save your dictation and meeting recordings as audio files. In History, open the ··· menu and choose Save audio…. Saved dictations are named with the app and the time. (v2.6.2)
- **More control over your Self-Learning Dictionary.** The Self-Learning Dictionary blocks a word after you undo or delete the same fix twice. You can now unblock those words yourself in Settings > Dictionary > Learn from.... (v2.6.2)
- **Fixed a bug with dictations ending on their own.** We found out that certain microphones emit dead silence between speech, and that could trick the app into ending a dictation prematurely. We've now fixed this. (v2.6.2)
- **Paste it yourself if you prefer.** Turn off Paste dictations automatically in Settings > Dictation Settings > Clipboard, and each dictation goes to your clipboard for you to paste with Cmd+V. (v2.6.2)
- **Custom Words in meeting transcripts.** Finished EnviousMeet transcripts now use your Custom Words, so names and terms you added are spelled your way more often. (v2.6.2)
- **Meeting recordings take less space.** Finished meeting recordings now use much less disk space on your Mac. Playback and everything else work as before. (v2.6.2)
- **Better speaker labels in calls.** Speaker labels group voices better and find names in more Zoom and Teams calls. (v2.6.2)
- **Free memory from the polish model.** With EG-1 or S1-mini, choose Unload polish model after in Settings > AI Polish to free its memory when you are not dictating. (v2.6.2)
- **Fixed a bug with dictation models not working.** 2.6.1 introduced a bug where some users were no longer able to use the Parakeet dictation engine. We've now addressed this. (v2.6.2)
- **Fixed freezes and other bugs.** Closing the main window no longer quits the app. We also fixed a few freezes and a case where Whisper could get stuck. (v2.6.2)
- **A Brand New History Tab Experience.** The UX has been redesigned to make engaging with your Dictations, Transcripts and Meetings more natural and enjoyable. We added a bunch of new functionality as well for power users. (v2.6.1)
- **Play back your dictations.** Introducing dictation playback. EnviousWispr now keeps a recording of your dictations on your Mac, so you can play it back in History. Recordings stay until you delete them, or for a keep period you choose in Settings > App Settings > Recordings. (v2.6.1)
- **Brand new, faster EG-1.** Brand new EG-1 models are faster, and the full-size EG-1 is more accurate, in English and 10 more languages. Pick the size that fits your Mac in Settings > AI Polish: EG-1, EG-1 Mini or EG-1 Micro. If you turned polishing off because it felt slow, give it another try. (v2.6.1)
- **EnviousWispr is now in the Share menu.** Share an audio or video file from a Mac app with Transcribe with EnviousWispr to get a transcript. Turn it on once in the macOS Share menu, check your settings, then press Start transcription. (v2.6.1)
- **The latest cloud AI models, plus smaller fixes.** EnviousWispr has been updated to support the latest cloud AI models. (v2.6.1)
- **Introducing "EnviousMeet" (Beta).** Meet your new AI meeting notepad: free, offline, and open source, with no awkward bots joining your calls. Jot down your own notes while EnviousMeet transcribes the conversation in the background and generates a clean summary right inside EnviousWispr. Every recording, transcript, and note stays on your Mac. Open EnviousMeet in Settings to set it up. (v2.6.0)
- **Faster History and new tabs.** History opens, searches, and scrolls quickly even with a very large library, and Delete All now finishes in the background. The tabs are now A, D, T, and M for All, Dictations, Transcripts, and Meetings (hover over any tab to see its full name). (v2.6.0)
- **Sticky cloud models and smarter AI Polish.** Dictation, Transcribe a File, and EnviousMeet each remember your chosen model per cloud provider, add new models without an app update, and let you download any Ollama library model by exact name in AI Polish. Polishing also preserves openings like "Sure," and "Got it.", restarts EG-1 or S1-mini on your next dictation if stopped externally, and updates Apple Intelligence status and warnings without a relaunch. (v2.6.0)
- **Smarter word learning, imports, and punctuation.** Learn from edits now picks up a name spelling if you fix it a second time, stops after two undos, preserves endings like "ChatGPT's", and shows blocked fixes in Dictionary with a Forget button to clear them. You can also import words and snippets from another dictation app, or turn off the spoken English "period" command via the new Configure… button next to Spoken punctuation. (v2.6.0)
- **More reliable pasting.** Pasting works across more apps and text boxes, including Raycast, Alfred, and Dvorak or other keyboard layouts, with fewer false "Copied" notices. (v2.6.0)
- **Easier mic setup and steadier performance.** Your first dictation asks for microphone access before recording, offers a quick button to fix missing permissions or microphones, and no longer ends early during pauses on certain USB webcam mics. This update also fixes a crash when quitting and resolves a macOS 14 issue where Transcribe a File could quit while finding speakers. (v2.6.0)
- **Fixed a Crash at Launch.** Fixed a crash at launch for some people using EnviousWispr in German. (v2.5.5)
- **Smoother Quitting.** More reliable quitting after using Whisper or Universal Live Preview, and less memory in use. (v2.5.5)
- **Pills Fit Long Messages.** Long pill messages now wrap across more lines. (v2.5.5)
- **Improved Dictation Engine: Parakeet Ultra.** In our tests across 24 languages, Parakeet Ultra made about 19% fewer word errors than the old Parakeet, at the same speed. It downloads and switches over on its own. (v2.5.4)
- **Improved Whisper Engine.** Whisper now runs on a new engine built for Apple Silicon. In our tests it made about 13% fewer errors, transcribed long recordings more than twice as fast, and stayed steady through a full day of dictation. (v2.5.4)
- **Introducing "Hold plus Space".** In Push to Talk with a modifier key such as Right Option, hold it and press Space to go hands-free. (v2.5.4)
- **Introducing "Casual mode".** Leave off the full stop at the end of each dictation. (v2.5.4)
- **Say More Symbols.** Say brackets, quotes, ampersands and more. (v2.5.4)
- **Introducing "Keep Out of Clipboard History".** A new switch asks clipboard history apps to skip your dictations. (v2.5.4)
- **Smoother Every Day.** Steadier record key, Bottom pills above the Dock, better Chrome pasting and fewer crashes. (v2.5.4)
- **Streamlined Settings with Instant Search.** Completely redesigned the settings UI to eliminate clutter, featuring a new search bar to quickly jump to any configuration option. (v2.5.3)
- **Modernized Menu Bar.** Refreshed the menu bar interface with a cleaner layout and faster access to primary controls. (v2.5.3)
- **Launcher Support (Raycast).** Dictation now works inside Raycast. (v2.5.3)
- **Quiet Update Notifications.** Added a toggle to prevent the menu bar icon from changing states when an update is available. (v2.5.3)
- **Spoken Punctuation (DE, FR, ES, IT).** Added spoken punctuation support for German, French, Spanish, and Italian using localized trigger words (e.g., "Diktiere Punkt" in German). (v2.5.3)
- **Expanded Regional Formatting.** Dictated phone numbers, timestamps, and email addresses now format accurately in more European languages. (v2.5.3)
- **Faster Local Polishing with EG-1.** Reduced latency when cleaning up and formatting longer dictations using the on-device EG-1 engine. (v2.5.3)
- **Updated Model Support.** Added support for Claude 5.5 and OpenAI gpt-6, alongside significant speed improvements when using Gemini 3.8 Flash. (v2.5.3)
- **Smarter Self-Learning Dictionary.** Tuned phrase detection to apply learned vocabulary fixes more consistently. (v2.5.3)
- **Escape Recovery & Undo.** Undo after Escape now pastes your words into the field you were in, or copies them to your clipboard if it can't paste. (v2.5.3)
- **Privacy controls.** Choose whether to share usage metrics and crash reports in Settings > Permissions. Crash report changes apply after a restart. When sending feedback, choose whether to attach diagnostics and preview the file first. (v2.5.2)
- **Word check loads on demand.** Envious Word Check now loads when a dictation or file transcription needs it instead of when EnviousWispr starts, and normally leaves memory after about 10 minutes without use. (v2.5.2)
- **Help before you send feedback.** When you press Send in Send Feedback, EnviousWispr shows up to three help articles that might answer your question. Read one, or send your message as you wrote it. On macOS 26 or later with Apple Intelligence on, you can mark each part of your message solved and choose not to send it. (v2.5.2)
- **Shortcut warning in Keybinds.** If macOS says a key combination is already taken, Settings > Keybinds shows a warning under that shortcut. (v2.5.2)
- **Clipboard fix for Chrome and ChatGPT.** Your clipboard comes back after you dictate into Chrome, Brave, Edge, Vivaldi, Arc or the ChatGPT app. (v2.5.2)
- **Pastes go to the Chrome window you started in.** Start dictating in one Chrome window, switch to another before you stop, and EnviousWispr goes back to the first window and pastes there. If you closed it, your words stay on the clipboard. (v2.5.2)
- **More time to Undo a learned word.** When Self-Learning saves a word, the Undo button stays for 4 seconds, with a bar showing the time left. (v2.5.2)
- **Smarter Self-Learning.** The Self-Learning Dictionary no longer learns edits that only add punctuation, such as "e mail" to "e-mail", and needs to be more certain before it learns from an edit you may not have finished. (v2.5.2)
- **Introducing the Self-Learning Dictionary.** When you correct a dictation, EnviousWispr detects the change and adds the intended term to your dictionary. (v2.5.1)
- **Now available natively in German.** Choose Deutsch in Settings > Appearance > Language, then relaunch to apply. (v2.5.1)
- **Paste Last Dictation.** ⌃⌘V drops your most recent transcription wherever your cursor is and ⌃⌘C copies it; Paste Last Dictation is in the menu bar too, and both shortcuts can be changed in Settings > Keybinds. (v2.5.1)
- **Better at remembering the text box.** EnviousWispr is better at pasting where it is supposed to paste. (v2.5.1)
- **Introducing Send Feedback.** Click the bug button beside Record to tell us what works and what doesn't, with an optional email if you'd like a reply. Your draft is saved on your Mac as you type. (v2.5.1)
- **Apple Intelligence polish is faster and cleaner.** On macOS 26 and 27 it finishes sooner, lays out spoken lists as lists and resolves more of your spoken corrections. (v2.5.1)
- **Lower, mute or pause audio while dictating.** Choose what your music and videos do while you dictate: Continue, Lower, Mute or Pause, on the Microphone page in Settings. (v2.5.1)
- **Import your snippets.** Bring snippets in from an exported file, a CSV, a pasted list, or straight from Wispr Flow or TypeWhisper, and review the list before anything is saved. (v2.5.1)
- **Dynamic variables in snippets.** Insert the current date, current time or your last copied text into a snippet. (v2.5.1)
- **English (UK) spelling.** Choose English (UK) as your dictation language and your text comes out in British spelling, like colour, organisation and centre. (v2.5.1)
- **A Dock icon, and a window that opens in front.** EnviousWispr appears in your Dock and the ⌘⇥ app switcher; turn off Show app in Dock under Settings > Appearance to keep it in the menu bar only. (v2.5.1)
- **Addresses, links and codes in eight languages.** With your dictation language set to French, Spanish, Polish, Dutch, German, Russian, Portuguese or Italian, spoken URLs, emails and technical codes come out written. (v2.5.1)
- **Versions, IP addresses and codes come out whole.** "version two point five point zero" becomes version 2.5.0 and "localhost colon three thousand" becomes localhost:3000. (v2.5.1)
- **Better support for /commands.** Spoken slash commands such as "slash clear" format as /clear, even with Spoken punctuation turned off. (v2.5.1)
- **Mouse wheel scrolling glides.** The mouse wheel moves farther per notch with a short smooth glide; trackpad scrolling is unchanged. (v2.5.1)
- **Introducing Transcribe a File.** Drop in a voice memo, lecture, meeting or video you already have and get back clean text, with speaker turns when the app can tell the voices apart, and, with a polisher selected, spoken lists laid out as real lists and the words the polisher removed, replaced or added marked up so you can see them. It takes one file at a time, transcribes it on your Mac, and the recording never leaves it; polish follows the polisher you pick, on-device by default. (v2.5.0)
- **Apple Intelligence polish improved on macOS 27.** On macOS 27, Apple Intelligence now removes the opening ums, lays out spoken lists and resolves more of your self-corrections, and long dictations that fit its larger model are no longer skipped. The Apple Intelligence card in Settings shows which model is running and its capacity on both versions. On macOS 26 the polishing itself is unchanged. (v2.5.0)
- **Improved capitalization when dictating into an existing sentence.** When you dictate after words you already typed, EnviousWispr matches your capitalization. If the app was busy, that matching could switch itself off until you relaunched; it now stays on in far more cases. (v2.5.0)
- **Dictated measurements keep their unit.** Say "the gap is 5 mm" or "120 mm Hg" and the unit comes through with the number. (v2.5.0)
- **No more freeze after sitting idle.** The speech engine now runs directly inside EnviousWispr instead of a separate helper that macOS could shut down behind its back, so the silent few-second freeze on the first press after idling is gone. (v2.5.0)
- **Spoken email addresses convert in more languages' own words.** While dictating in English, an address spoken with another language's words for at and dot, such as "marco arroba esempio punto com", comes back as marco@esempio.com, and addresses ending in a country domain such as .de, .nl or .fr convert too. (v2.5.0)
- **The recording pill honours Reduce Motion.** With Reduce Motion on in macOS, the pill no longer breathes, flashes or pulses; the colours stay so a warning still reads as a warning. (v2.5.0)
- **History tells a dictation from a transcript.** Each row says which kind it is, and All, Dictations and Transcripts buttons above the list show one kind or both. (v2.5.0)
- **Eight small fixes** across dictation, paste and History, including a cancel that stops waiting on a stalled transcription and keeps your audio for recovery on the next launch, digit-by-digit decimals that format as one number, and a paste that no longer waits on an unresponsive target app. (v2.5.0)
- **A second on-device polish model, S1-mini by Superwhisper.** A small open model for cleaning up dictation, now an option beside EG-1 in AI Polish settings. A 484 MB download, runs on your Mac, and free. Three writing style settings, Tone, Structure and Context, let you choose how it writes. Happiest in English. EG-1 stays the recommended choice. (v2.4.7)
- **Snippets.** Say a keyword, then a short phrase, and the text you saved is pasted word for word. A fresh install starts with six working examples to try. (v2.4.7)
- **More of EnviousWispr is switched on from the start.** Escape Recovery, Live Preview and the recording sounds are now on by default, and each is a switch you can turn off. Quick Add has moved to Control Shift W so it no longer shares a key with recording. (v2.4.7)
- **Add a custom word to your dictionary with a click of a button.** Highlight a misheard word anywhere on macOS, press the Quick Add keybind, and save the right spelling without opening Settings. A small panel ranks it against the words you have already saved, so one Return usually finishes the job. It is also in the menu bar menu. (v2.4.6)
- **A new pill design for recording, and a practice run during setup.** Choose between recording pill designs in Appearance, and try dictation before onboarding ends. (v2.4.6)
- **Dictated web addresses come out ready to use.** Stray periods and dot words around a spoken address are cleaned up, a garbled https is repaired before polish sees it, and pasting into a browser's address bar no longer adds a trailing space. (v2.4.6)
- **Real German, Dutch, Danish and Norwegian words are no longer deleted.** Filler removal now reads the language you are dictating in, so "er" and "um" survive where they are real words. (v2.4.6)
- **Recover a dictation you cancelled by mistake.** Escape Recovery is on by default, so hitting your cancel keybind keeps the text for 24 hours instead of throwing it away. The Cancel button still discards deliberately. Only the transcript is kept, never the audio. (v2.4.5)
- **See your words as you speak.** The recording pill can now show what it is hearing, live, with a choice of two preview engines. The text you actually get is unchanged: it is still transcribed from the whole recording when you stop. (v2.4.5)
- **Dictation no longer records silence on a virtual microphone.** If your Mac's default input was a virtual device (Krisp, Loopback, BlackHole, an aggregate, a meeting app's mic), the app bound it and captured nothing at all. It now prefers a real microphone. (v2.4.5)
- **EG-1 retrained on its weakest spots.** Announcing a list out loud produces a real list far more often, and changes of mind mid-sentence now land level with a frontier cloud model on our held-out benchmark. It is also about 14% faster. (v2.4.5)
- **Bring your vocabulary over from another dictation app.** Custom words import from eight other Mac dictation apps, from a file, or from a pasted list, and export to a backup you own. (v2.4.1, expanded in v2.4.5)
- **Use the Globe key for dictation.** The Globe key, marked Fn on many Macs, works as your keybind. (v2.4.4)
- **Bluetooth and USB audio properly supported**, with customizable sound cues and your choice of recording pill location. (v2.4.0)
- **Meet EG-1**, our own on-device polish model, and a full visual refresh of Settings. (v2.3.0)
- **Dark mode, and recordings up to an hour long.** (v2.2.0)

See the [full release history](https://github.com/saurabhav88/EnviousWispr/releases) for every version.

## Quick Start

Install with [Homebrew](https://brew.sh):

```bash
brew install --cask saurabhav88/tap/enviouswispr
```

Or download manually:

1. Download [EnviousWispr.dmg](https://enviouswispr.com/download?source=github_readme&utm_source=github&utm_medium=referral&utm_campaign=enviouswispr-evergreen-readme) from the latest release
2. Drag to Applications, launch
3. Grant **Microphone**, **Accessibility**, and (on first paste fallback) **Automation** permissions when prompted
4. Set your preferred keybind on the Keybinds page
5. Start talking

**For meetings:** click **EnviousMeet** in the sidebar and follow the short setup. Then choose **Start Meeting Recording** from the menu bar, or let EnviousMeet offer to take notes when a call starts.

**Optional:** Turn on AI polish on the AI Polish page. Keep it fully on-device with EG-1 (recommended, macOS 14+), S1-mini by Superwhisper, Apple Intelligence (macOS 26+), or Ollama, or add an OpenAI, Gemini, or Claude API key.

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
