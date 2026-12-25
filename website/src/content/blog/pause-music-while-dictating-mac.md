---
title: "How to Pause Music Automatically While You Dictate on a Mac"
description: "Stop background music from drowning out your dictation. Pause, lower, or mute audio only while you speak, and let it come back when you stop."
topic: tips-troubleshooting
pubDate: 2026-09-28
updatedDate: 2026-12-25
tags: ["dictation", "macos", "audio", "productivity"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "pause music while dictating mac"
  - "mute audio when dictating"
  - "dictation background music"
  - "lower volume while dictating mac"
  - "spotify pauses when dictating"
faqs:
  - question: "Can my Mac pause music automatically while I dictate?"
    answer: "Yes, with EnviousWispr, a free dictation app for Mac. Open Dictation Settings > Microphone and set Media during dictation to Pause. Your active music, video, or podcast pauses when you dictate and resumes when you stop (falling back to Music and Spotify if macOS blocks the system route)."
  - question: "What is the difference between Lower, Mute and Pause?"
    answer: "Lower turns your current speakers or headphones down to about half for the dictation and restores volume after, unless you adjusted volume yourself. Mute silences that output for the take. Pause stops what was playing and resumes it when you finish. Continue leaves audio alone."
  - question: "Will Lower or Mute also quiet a video call?"
    answer: "Yes. Lower and Mute apply to everything playing through your output device, including calls in progress and spoken screen-reader feedback, unless EnviousMeet is recording that meeting. Pause affects only the media playing when you started."
  - question: "Why does background music affect dictation at all?"
    answer: "If your speakers are playing music, your microphone can pick it up alongside your voice. Pausing or muting playback while you talk keeps speaker audio out of the recording, and lowering it makes that bleed quieter."
---

You're listening to a playlist, you press your dictation key, and you start talking over the chorus. The microphone hears both of you. Or you're wearing headphones and realize halfway through a sentence that you can't hear yourself think over the podcast.

Having EnviousWispr, a free dictation app for Mac, handle playback for you means you never have to touch the media keys before or after a thought.

## Where to turn it on

Click the menu bar icon and choose **Open EnviousWispr**, then go to **Dictation Settings** > **Microphone**. Directly above **Microphone readiness** sits **Media during dictation**, with four options:

| Choice | What it does while you dictate | When you stop |
|---|---|---|
| **Continue** | Leaves your audio playing as it is | Nothing to undo |
| **Lower** | Turns your current speakers or headphones down to about half | Restores your previous volume (unless you changed volume yourself during the dictation) |
| **Mute** | Silences your current speakers or headphones | Restores your previous volume (unless already muted or changed by you) |
| **Pause** | Pauses active playback (Spotify, Music, a browser video, or a podcast app) | Resumes that same song or video if it's still paused at the same spot |

It starts on **Continue**, so nothing changes until you pick one of the other three.

## Which one to pick

Pick **Pause** when you're listening to podcasts, audiobooks, or songs you don't want to miss, since the same track picks up right where it stopped (anything you start mid-dictation keeps playing). Pick **Lower** when faint background music helps you stay in flow and you just want room to hear yourself think. Pick **Mute** when you want instant quiet on speakers or headphones without caring where playback paused. If you're on a call or rely on spoken feedback from a screen reader, keep **Continue** selected.

## A few limits before you pick

- **Lower and Mute affect the whole output.** Everything playing through your chosen speakers or headphones gets quieter or muted, including calls and screen readers. One built-in safeguard: while an **EnviousMeet** meeting is starting, recording, or stopping, dictation skips lowering, muting, and pausing so it won't disturb the call audio.
- **Volume tracking follows the output active at start.** If you switch from speakers to headphones mid-dictation, the new output isn't lowered or muted. And if you turn the volume knob yourself during a dictation, your new level stays afterward instead of snapping back.
- **Pause uses macOS playback controls, with a two-app fallback.** Pause normally reaches the active Now Playing source macOS reports, though if a macOS update blocks that system route, EnviousWispr falls back to pausing Apple Music and Spotify only (and shows a note on the Microphone page; the first take after granting Automation permission isn't paused). See [Choosing Your Microphone](/help/choosing-your-microphone/) for details.
- **Some outputs lock their volume.** External displays connected over HDMI, for instance, don't let apps adjust volume; the Microphone page tells you if **Lower** or **Mute** isn't available on your current output.

## Other things that help a clean recording

If room noise is still getting in the way, check which input is selected in [Choosing Your Microphone](/help/choosing-your-microphone/). EnviousWispr has no noise suppression toggle and leaves the audio your speech model transcribes untouched (only speech detection reads a separate copy with low-frequency rumble reduced), which [Noise Suppression](/help/noise-suppression/) explains in full. If you work somewhere you need to keep your voice down, [Dictate in a Whisper](/blog/dictate-in-a-whisper-soft-speech/) covers soft speech.

Once **Media during dictation** is set to **Pause**, **Lower**, or **Mute**, your playback gets out of the way the moment you start speaking: **Pause** stops and resumes the track, while **Lower** and **Mute** step your volume down and bring it back when you're done. You can also tune your recording pill, chimes, and keybinds on the [Make it yours](/customization/) page.
