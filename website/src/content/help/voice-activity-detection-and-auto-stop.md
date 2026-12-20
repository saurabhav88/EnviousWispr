---
title: "Stop Recording Automatically When You Stop Talking"
description: "Having a recording end by itself once you stop talking, and how to fix it stopping too early or too late."
category: "audio-and-microphone"
section: "Audio Processing"
order: 4
keywords: ["auto stop", "stops on silence", "stops too early", "cuts me off", "pause", "silence", "vad", "keeps going after i stop", "waits too long", "voice activity detection", "stop recording on silence", "pause duration", "stops mid sentence"]
related: ["hands-free-mode-long-dictation", "first-word-gets-cut-off"]
updated: 2026-12-20
deflection: "show_but_always_send"
---
EnviousWispr can end a recording by itself once you stop talking, so you do not have to press your keybind again. This is off by default. Switch it on first.

With auto-stop off, a connected microphone that sends only digital silence never ends a recording; with auto-stop on, silence after you have spoken counts as a pause like any other. While the recording is still running, the pill shows a notice (when **Warn when the microphone is silent** is on). See [Empty or Missing Transcription](/help/empty-or-missing-transcription/).

### Turn on auto-stop

1. Go to **Dictation Settings** \> **Engine**.
2. Under **APPLIES TO ALL MODELS**, switch on **Stop recording on silence**.
3. Use the **Pause duration** slider to set how long a pause has to be, from half a second to five seconds. The default is one and a half seconds.

A longer setting gives you more time to pause mid-sentence and makes auto-stop wait longer after you finish speaking.

### Choose a pause length

| Setting | What it does |
| :--- | :--- |
| **Half a second** | Ends recordings quickly, but an ordinary pause for thought is often enough to stop it. |
| **One and a half seconds** | A reliable starting point for normal speech. |
| **Up to five seconds** | Suits speakers who pause often in the middle of a sentence. |

### Recording stops while I am still thinking

Raise **Pause duration** on the **Engine** tab of **Dictation Settings**, up to five seconds. Or switch **Stop recording on silence** off and end every recording yourself with your keybind.

### Recording does not stop by itself

Check that **Stop recording on silence** is switched on. It is off by default. If it is on and recordings still run long, lower **Pause duration**, or end the recording with your keybind.

### Silence is cut out of my dictation

EnviousWispr identifies speech so it can trim silence before a batch transcription. Parakeet Ultra can remove gaps between speech; Whisper can trim the beginning and end. The Cohere models do not trim silence this way. When trimming would remove too much or has no usable speech range, the app can use the full recording instead. Faster Transcription processes audio while you speak, so it does not use the same trimming path.

This trimming happens whether or not auto-stop is switched on. It runs entirely on your Mac and needs no setup. It works from a copy of your audio with low rumble (fans, engines, air conditioners) taken out. That rumble filter is used only to detect speech. It is not applied to the audio the speech engine transcribes.

If a noisy room is the problem, read [_Noise Suppression_](/help/noise-suppression/).
