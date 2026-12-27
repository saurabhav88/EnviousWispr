---
title: "Empty or Missing Transcription"
description: "What to check when you finish a recording and no text appears."
category: "troubleshooting"
section: "Transcription Issues"
order: 3
keywords: ["nothing happens", "no text", "empty", "microphone not working", "mic not working", "not hearing me", "no output", "blank", "nothing appears", "not transcribing", "not working at all", "silent", "no sound", "meter is flat", "cant hear me", "not hearing anything", "isn't sending sound", "microphone silent"]
related: ["choosing-your-microphone", "granting-permissions-microphone-accessibility-and-automation"]
updated: 2026-12-27
deflection: "show_but_always_send"
---
A brief press without speech can end quietly with nothing pasted. If you spoke and no text appeared, open **History** first. If your dictation is there, use [Paste Not Working?](/help/paste-not-working/) to get it back. If no transcript was created, work through the microphone and model checks below.

### Microphone not working: check that EnviousWispr can hear you

Watch the recording pill on screen while you talk. Its meter moves with your voice, and on a Mac that can show them, your words appear in the pill as you speak. If the meter stays flat and no words appear, your microphone is not reaching the app. Check the microphone permission under **App Settings** > **Permissions**, any hardware mute switch, and the selected microphone under **Dictation Settings** > **Microphone**.

### Allow the microphone

macOS requires explicit permission for an app to use your microphone. Open **System Settings** > **Privacy & Security** > **Microphone**. EnviousWispr should be in the list with its switch on.

If EnviousWispr is not in the list, macOS has not been asked yet. Open **App Settings** > **Permissions** in EnviousWispr and click **Request Access** under **Microphone**. macOS then asks you to allow access. See [Granting Permissions](/help/granting-permissions-microphone-accessibility-and-automation/).

### Check for a hardware mute

A physical mute switch stops your voice reaching the app even when everything else is set up correctly. Check the microphone itself, the cable, and any switch on a desk stand. Many headsets have a mute switch on the earcup or a button partway down the cable. A muted microphone still records, but it records only silence.

### The pill says your microphone isn’t sending sound

Some microphones stay connected but send only digital silence: no sound at all, not even room noise. A mute switch or a Bluetooth headset that has not woken up can cause it.

When **Warn when the microphone is silent** is on (the default), the recording pill shows two stages of notice:

- **After 5 seconds of silence mid-dictation, or 6 seconds from the start:** the pill shows **We’re not hearing anything from your microphone.**
- **After 15 seconds of silence:** the pill shows **Your microphone isn’t sending sound. Stop and check it in Settings.**

The recording keeps going, so what you said before the silence is kept. Words you say while the microphone is silent are not captured. When sound comes back, the notice goes away by itself.

If you see this notice, check the mute switch, the cable or the Bluetooth connection, and the microphone selected on the **Microphone** tab of **Dictation Settings**.

This notice is for a microphone that still looks connected but sends silence; a microphone that is switched off can look like that too. When EnviousWispr detects that the microphone was disconnected, or a recording starts without receiving any audio at all, the recording can end, and the pill tells you what happened instead.

To hide the notice, switch off **Warn when the microphone is silent** on the **Microphone** tab. Without **Stop recording on silence**, digital silence never ends a recording. With it on, digital silence after you have spoken counts as a pause, so a dictation ends after the pause length you choose.

### Pick the right microphone

EnviousWispr needs to listen to the device you are actually speaking into. Open **Dictation Settings** > **Microphone**. When it is set to **Auto**, EnviousWispr records from whatever input your Mac is using, which may not be the device at your mouth. Pick a specific device from the list to remove the doubt.

If your Mac's default input is a virtual or aggregate device, **Auto** uses an available real microphone instead, because the virtual input may not carry your voice. A virtual device is still used when it is the only input on your Mac. If you deliberately route your microphone through one, choose it explicitly in the picker.

If you record through an audio interface with more than one input, such as a Focusrite Scarlett, also check the **Mic is on** control next to the device picker. EnviousWispr listens to Input 1 unless you pick another, and a microphone plugged into Input 2 records silence until you do. See [Choosing Your Microphone](/help/choosing-your-microphone/).

### Wait for the speech model to finish downloading

The app downloads its speech model on first launch. Until that download finishes, there is nothing to transcribe your voice with. Progress is shown on screen. If you press your keybind before the model is installed or ready, EnviousWispr shows a notice and does not start recording. Wait for it to be ready, then press the keybind again and speak.

The exception is a model that EnviousWispr unloaded to save memory. Pressing your keybind starts recording right away while the model reloads, so go ahead and speak.

### Recording was too short

Very brief audio does not give the speech model enough to work with. A recording of well under a second may come back empty. Hold the keybind a moment longer, and pause for a beat before you start speaking.

### Speaking quietly or far from the microphone

Quiet audio can register as background noise rather than speech. Speaking softly or sitting far from the microphone is a common reason a recording comes back looking silent. Move closer, or use a headset microphone.
