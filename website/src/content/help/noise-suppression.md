---
title: "Noise Suppression"
description: "There is no noise suppression setting, and what to do when a noisy room hurts your dictation."
category: "audio-and-microphone"
section: "Audio Processing"
order: 3
keywords: ["noise", "background noise", "noisy room", "cafe", "fan", "noise cancelling", "suppression", "echo", "inaccurate in noisy room", "air conditioner", "loud room"]
related: ["voice-activity-detection-and-auto-stop"]
updated: 2026-12-25
deflection: "show_but_always_send"
---
EnviousWispr has no noise suppression setting and does not filter background noise out of the audio your speech engine transcribes. Speech detection can still trim silence on some transcription paths; see [how silence trimming works](/help/voice-activity-detection-and-auto-stop/#silence-is-cut-out-of-my-dictation). When background noise lowers accuracy, improve what reaches the microphone physically.

### Dictation is inaccurate in a noisy room

Because EnviousWispr passes your microphone audio directly to the speech engine, raising the ratio of your voice to room noise improves transcription accuracy.

1. **Move closer to your microphone.** Decreasing the distance between your mouth and the microphone makes your voice louder relative to the room.
2. **Switch to a headset or close-range microphone.** A headset microphone or directional USB mic placed near your mouth picks up less background chatter and room echo than a laptop mic across a desk.
3. **Compare takes in History.** Dictate the same sentence both ways and inspect the results in **History** to confirm which microphone gives cleaner output.

### Is there a way to turn on noise suppression?

No. An older version of EnviousWispr included a noise suppression switch, which was removed because filtering audio before transcription hurt accuracy more than it helped and added a noticeable delay to every recording. Nothing needs switching off after an update.

### Does EnviousWispr filter out fan or air conditioner rumble?

Only for speech detection, not for transcription. Speech detection checks a copy of your audio with low rumble reduced so fans and air conditioners do not look like speech. That filter is never applied to the audio your speech engine transcribes. Read [Stop Recording Automatically When You Stop Talking](/help/voice-activity-detection-and-auto-stop/) for how silence trimming differs between speech models.
