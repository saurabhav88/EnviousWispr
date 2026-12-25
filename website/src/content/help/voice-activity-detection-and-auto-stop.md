---
title: "Stop Recording Automatically When You Stop Talking"
description: "Having a recording end by itself once you stop talking, and how to fix it stopping too early or too late."
category: "audio-and-microphone"
section: "Audio Processing"
order: 4
keywords: ["auto stop", "stops on silence", "stops too early", "cuts me off", "pause", "silence", "vad", "keeps going after i stop", "waits too long", "voice activity detection", "stop recording on silence", "pause duration", "stops mid sentence"]
related: ["hands-free-mode-long-dictation", "first-word-gets-cut-off"]
updated: 2026-12-25
deflection: "show_but_always_send"
---
EnviousWispr can end a recording by itself once you stop talking, so you do not have to press your keybind again. **Stop recording on silence** is off by default and must be switched on in **Dictation Settings** > **Engine**.

With auto-stop off, exact silence does not itself end a take, though the one-hour (60-minute) cap still applies. With auto-stop on, silence after you have spoken counts as a pause and ends the take once it reaches your **Pause duration**. While a silent recording is still running, the recording pill shows a notice when **Warn when the microphone is silent** is on. See [Empty or Missing Transcription](/help/empty-or-missing-transcription/).

### Turn on auto-stop

Enable auto-stop when you use **Toggle** or hands-free mode and want recordings to finish automatically after a pause.

1. **Open Engine settings.** Go to **Dictation Settings** > **Engine**.
2. **Switch on auto-stop.** Under **APPLIES TO ALL MODELS**, turn on **Stop recording on silence**.
3. **Set your pause length.** Move the **Pause duration** slider to set how long a silence ends the recording, from half a second (`0.5s`) to five seconds (`5.0s`). The default is `1.5s`.

The toggle stays on, and the EnviousWispr menu bar menu confirms **Auto-stop on silence: On** (and shows **Auto-stop: Active** with your timeout while a recording is running). A longer **Pause duration** gives you more time to think mid-sentence and waits longer after you finish speaking.

### Choose a pause length

| Setting | What it does |
| :--- | :--- |
| **0.5s (half a second)** | Ends recordings quickly, though an ordinary pause for thought is often enough to stop it. |
| **1.5s (one and a half seconds)** | The default starting point for normal speech. |
| **Up to 5.0s (five seconds)** | Suits speakers who pause often in the middle of a sentence. |

### Recording stops while I am still thinking

Raise **Pause duration** under **Dictation Settings** > **Engine**, up to `5.0s`. If pauses vary widely, switch **Stop recording on silence** off and end each recording manually with your keybind.

### Recording does not stop by itself

Verify that **Stop recording on silence** is turned on under **Dictation Settings** > **Engine**, since it is off by default. If it is on and recordings still run long after you finish, lower **Pause duration**, or end the recording with your keybind.

### Silence is cut out of my dictation

EnviousWispr uses on-device speech detection to trim silence around batch transcriptions when streaming is not used. How silence is trimmed depends on your active model and settings:

| Path | Silence trimming behavior |
| :--- | :--- |
| **Parakeet Ultra** (batch) | Can remove silence gaps between segments of speech. |
| **Whisper** (batch) | Can trim leading and trailing silence using detected speech timestamps. |
| **Cohere Large / Small** | Decodes the full recording without trimming silence this way. |
| **Faster Transcription** | Skips batch trimming when streaming is available and processes audio as you speak instead. |

When trimming would drop too much audio, EnviousWispr passes the full recording to the speech engine instead. A take with no detectable speech or usable audio signal can finish without transcription.

Silence detection runs automatically on your Mac whether auto-stop is on or off. It inspects a copy of your audio with low rumble (fans, engines, air conditioners) filtered out. That rumble filter is used only to detect speech and is never applied to the audio your speech engine transcribes.

If background noise is hurting accuracy in a noisy room, read [Noise Suppression](/help/noise-suppression/).
