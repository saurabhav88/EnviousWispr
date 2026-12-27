---
title: "First Word Gets Cut Off"
description: "Why the start of a dictation can go missing, and how to stop it."
category: "troubleshooting"
section: "Transcription Issues"
order: 4
keywords: ["first word", "cut off", "clipped", "missing the beginning", "loses the start", "chops the first word", "beginning missing", "first word missing", "start of sentence missing", "microphone readiness", "airpods first word"]
updated: 2026-12-27
deflection: "can_resolve"
---
The start of your speech can go missing if the microphone is still waking up as you begin to talk. To reduce that risk: pause briefly after pressing your keybind, or keep the microphone awake for longer.

### The first word is missing from my dictation

1. **Pause briefly.** Wait a beat after pressing your keybind before you begin to speak.
2. **Keep the microphone awake for longer.** Go to **Dictation Settings** > **Microphone** and set **Microphone readiness** to **60 sec** or **Always**.

You will know it worked when your next few dictations open with the exact word you meant to say.

### What Microphone readiness does

**Microphone readiness** sets how long the microphone stays active after each dictation. While it is active, EnviousWispr also keeps the half second of audio from right before you pressed the key, so an early start is still captured. Once the microphone has shut down, there is no earlier audio to keep, and the first word or two can be lost.

| Setting | How long the microphone stays ready | Trade-off |
|---|---|---|
| **Off** | Shuts down straight away | Lowest power use, slowest start, no earlier audio kept |
| **10 sec, 30 sec, 60 sec** | Stays ready for that duration after each dictation | Default is **30 sec** |
| **Always** | Stays ready continuously | macOS microphone indicator may stay visible in the menu bar, and power use may go up |

### With Fast Bluetooth Mode on

On macOS 26 and later, **Fast Bluetooth Mode** shortens the delay before dictation starts with a supported headset. It is off by default. Turn it on for each headset in **Dictation Settings** > **Microphone**, under **Bluetooth**. While it is on for the microphone you are using, **Microphone readiness** is dimmed and has no effect on that microphone, though it still applies to your other microphones. The first dictation after connecting can still start late. See [Bluetooth and AirPods](/help/bluetooth-and-airpods/).

### When a word can still go missing

Some situations need the microphone to wake from a completely inactive state, and those can still cost you a word:

- Your first dictation after opening the app.
- The first dictation after your **Microphone readiness** time has run out.
- The first dictation after connecting AirPods or another Bluetooth headset, which takes a moment to switch into microphone mode. Read [Bluetooth and AirPods](/help/bluetooth-and-airpods/).
