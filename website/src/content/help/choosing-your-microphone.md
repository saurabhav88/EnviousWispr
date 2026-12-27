---
title: "Choosing Your Microphone"
description: "Letting EnviousWispr follow your Mac's microphone, choosing one yourself, and handling audio that plays while you dictate."
category: "audio-and-microphone"
section: "Input Configuration"
order: 1
keywords: ["microphone", "mic", "input device", "which microphone", "headset", "usb mic", "external mic", "built in mic", "change microphone", "wrong microphone", "music", "spotify", "pause music", "lower the volume", "duck", "mute music while dictating", "other audio", "youtube", "audio interface", "focusrite", "scarlett", "virtual microphone", "wrong input", "records silence", "microphone not responding", "can't reach your microphone", "audio driver", "stuck driver", "zoom", "teams", "krisp", "how to fix"]
related: ["bluetooth-and-airpods", "empty-or-missing-transcription"]
updated: 2026-12-27
deflection: "can_resolve"
---
EnviousWispr follows whichever microphone your Mac is set to, or uses a specific device you choose. Both choices live under **Dictation Settings** > **Microphone**.

### Use whichever microphone my Mac is set to

**Auto** is the default and suits most setups. It records from the input your Mac is currently set to, and follows that input as devices come and go.

To change what **Auto** follows, set your input in **System Settings** > **Sound**. The **Input device** row on the **Microphone** tab shows which device **Auto** is currently using.

### Auto picked a virtual device and records silence

If your Mac's input is a virtual or aggregate device, **Auto** uses an available real microphone instead, because a virtual input may not carry your voice. If a virtual device is the only input on your Mac, EnviousWispr still uses it.

If you deliberately route your microphone through a virtual device, choose that device explicitly in the **Input device** picker.

### Always use one specific microphone

Choosing a specific device tells EnviousWispr to prefer your selected mic while it is available, regardless of what your Mac uses for system sound. If that microphone is unavailable when you start recording, EnviousWispr falls back to your Mac's system input (or another available real microphone).

1. **Open EnviousWispr.** Click the EnviousWispr icon in the menu bar and choose **Open EnviousWispr**.
2. **Go to Microphone settings.** Click **Dictation Settings** in the sidebar, then **Microphone**.
3. **Select your microphone.** Choose your microphone from the **Input device** picker.

The picker shows the active device name and indicates whether **Auto** is selected, confirming your choice.

You can also switch without opening the window: click the EnviousWispr icon in the menu bar, choose **Microphone**, and pick **Auto** or a listed microphone. That menu stays in sync with **Dictation Settings** > **Microphone**.

### My audio interface records from the wrong input

Audio interfaces such as a Focusrite Scarlett have two or more inputs, and EnviousWispr records from Input 1 unless you specify another channel. When the selected device has more than one input, a **Mic is on** control appears below the **Input device** picker. Pick the input your microphone is plugged into, and EnviousWispr remembers that choice for that device.

If your microphone is on the wrong input, a recording may end with a notice that names the device and points you to this setting. If the input numbers do not match the sockets on your interface, try the next input.

- **Scarlett Solo 4th Gen:** the XLR socket is Input 2, so pick Input 2. If you turned on "Combine inputs", Input 1 already carries your microphone and needs no change.
- **Scarlett Solo 3rd Gen:** the XLR socket is Input 1.

To record two people at once, use the mix your interface provides. **Mic is on** listens to one input. Combining devices with a macOS Aggregate Device is not recommended.

### My microphone was unplugged during a recording

If a microphone disconnects mid-sentence, EnviousWispr tries to transcribe the audio it captured before the disconnect, rather than losing the entire recording.

### When EnviousWispr can't reach your microphone

If you see "EnviousWispr can't reach your microphone" when you start dictating, macOS did not answer when EnviousWispr asked to start the microphone. A meeting recording can show the same notice when it starts. The notice includes a **How to fix** button that opens this section.

One possible cause is another app's audio driver that stopped responding. Apps that add their own microphones or speakers, such as Zoom, Microsoft Teams or Krisp, install these drivers. EnviousWispr cannot see what is blocking the microphone, so this is only one possibility.

Work through these steps in order, and try dictating again after each one:

1. **Try again in a few seconds.** If the driver was only busy for a moment, the next attempt works.
2. **Quit apps that add audio devices.** Quit Zoom, Teams, Krisp or any other app that installs a microphone or speaker driver, then try dictating again.
3. **Restart your Mac.** Save your work first. A restart starts every audio driver fresh, and it usually resolves the block.
4. **Update or remove the driver.** If the notice keeps coming back, update that app, or remove its audio driver by following the instructions from the app's maker.

If the notice still appears after restarting, [send feedback from the app](/help/sending-feedback/) and describe what you were doing when it appeared.

### I use AirPods or a Bluetooth headset

If your AirPods are your Mac's input, EnviousWispr records from them, and the headset drops out of music mode while the microphone is active. See [Bluetooth and AirPods](/help/bluetooth-and-airpods/) to learn how to shorten the startup delay (including **Fast Bluetooth Mode**) and control when music mode returns.

### Music keeps playing while I dictate

EnviousWispr can lower, mute or pause music, podcasts and videos while you dictate, then restore them when you finish. Open **Dictation Settings** > **Microphone** and choose an option under **Media during dictation**, directly above **Microphone readiness**. The default is **Continue**.

| Option | What happens while you dictate | What happens when you stop |
| :--- | :--- | :--- |
| **Continue** | Music and other audio keep playing unchanged. | Audio continues normally. |
| **Lower** | Lowers your current speakers or headphones to about half volume. | Restores your previous volume level. |
| **Mute** | Silences your current speakers or headphones completely. | Restores your previous volume level. |
| **Pause** | Pauses whatever was playing when you started (Spotify, Music, YouTube or a podcast app). | Resumes only the item EnviousWispr paused. |

The start and stop chimes still play. Output volume lowers a moment after the start chime so the chime is not cut off. Anything you start playing mid-recording keeps going.

### Lower or Mute is not available

Some speakers and headphones, such as a display connected over HDMI, do not allow apps to change their volume. When that happens, the **Microphone** tab notes below **Media during dictation** that **Lower** or **Mute** is unavailable on your current output.

### My volume did not come back after dictating

EnviousWispr leaves your volume alone in a few edge cases so it never overrides your own changes or misbehaves on a switched output.

- **You adjusted volume mid-take:** EnviousWispr only restores the volume if it is still at the level EnviousWispr set.
- **Your Mac was already muted:** EnviousWispr leaves it muted after the recording finishes.
- **You switched outputs mid-take:** Audio is quiet only on the output selected when recording began, and switching mid-take skips restoration on the new output.
- **EnviousWispr quit or crashed mid-take:** On relaunch, EnviousWispr tries to restore the original output if it is available and its volume or mute state still matches what the app set.

**Lower** and **Mute** affect everything your Mac plays through that output, including a call in progress and spoken feedback from a screen reader.

### Pause did not resume my music

**Pause** resumes only what it paused, and only if that item is still paused when you finish. If you switch to another song, tab or app during a take, or press play yourself, EnviousWispr leaves playback as you left it.

**Pause** reaches every player through a part of macOS that Apple has not opened up to apps. If a macOS update turns that route off, EnviousWispr falls back to pausing Music and Spotify only, and the **Microphone** tab notes this beneath **Media during dictation**. On that fallback, macOS asks the first time whether EnviousWispr may control Music or Spotify: that first take is not paused, and every take after you allow it pauses and resumes normally.
