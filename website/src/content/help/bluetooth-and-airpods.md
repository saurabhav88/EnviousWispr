---
title: "Bluetooth and AirPods"
description: "What to expect when you dictate with AirPods or a Bluetooth headset, and how to fix the usual problems."
category: "audio-and-microphone"
section: "Input Configuration"
order: 2
keywords: ["airpods", "air pods", "bluetooth", "wireless headphones", "headphones", "earbuds", "sounds muffled", "quality drops", "music stops", "beats", "headset", "music sounds worse", "first word missing", "bluetooth tips", "built-in microphone instead", "voiceover", "keyboard only", "menu bar"]
related: ["choosing-your-microphone"]
updated: 2026-12-25
deflection: "show_but_always_send"
---
AirPods and Bluetooth headsets work with EnviousWispr, with two hardware trade-offs: sound quality drops while the microphone is open, and a Bluetooth microphone may take 1 to 2 seconds to wake after an idle period.

### My music sounds worse when I dictate with AirPods

A Bluetooth headset uses separate modes for listening to music and sending microphone audio, and it cannot run both at once. When EnviousWispr opens the microphone, your headset switches to microphone mode and playback quality drops.

The quality stays low until EnviousWispr releases the microphone. With **Microphone readiness** at its default of **30 sec**, your headset can stay in microphone mode for up to 30 seconds after you finish dictating.

To bring music quality back as soon as you finish:

1. **Open Microphone settings.** Go to **Dictation Settings** > **Microphone**.
2. **Turn readiness off.** Under **Microphone readiness**, select **Off**.

The **Off** segment stays selected, and EnviousWispr releases the microphone after each dictation so your headset can return to music mode. Because the microphone must wake up from scratch on the next recording, the first word is more likely to be clipped if you start speaking immediately. Read [First Word Gets Cut Off](/help/first-word-gets-cut-off/) if that happens.

You can also avoid the mode switch completely by recording from your Mac's built-in microphone while listening through your headset.

### Use my Mac's microphone instead of my AirPods

With **Auto** selected in **Input device**, EnviousWispr records from whatever input macOS is using. If your AirPods are set as your Mac's input, EnviousWispr uses them.

To keep your AirPods in music mode and dictate through your Mac's built-in microphone instead, use either method:

| Method | Where to change it | Effect |
| :--- | :--- | :--- |
| **Change in EnviousWispr** | **Dictation Settings** > **Microphone** > **Input device** | Locks EnviousWispr to your built-in mic without changing other apps. |
| **Change in macOS** | **System Settings** > **Sound** > **Input** | Changes the system input for EnviousWispr (**Auto**) and other Mac apps. |

Read [Choosing Your Microphone](/help/choosing-your-microphone/) for more on how **Auto** and fixed device choices behave.

### The first word is missing with my Bluetooth headset

After the microphone has been idle, a Bluetooth headset takes a moment to switch into microphone mode. If you speak right away, the start of your sentence can be lost. This can happen after any idle stretch, not only on the first recording after you connect.

Wait 1 to 2 seconds after pressing your keybind before you start talking. In **Push to Talk** mode, keep holding the keybind during that pause. In **Toggle** mode, press the keybind once and wait before speaking.

Keeping **Microphone readiness** on **30 sec** (the default), **60 sec** or **Always** also keeps follow-up dictations ready without the wake delay. A built-in or wired microphone avoids this startup delay completely.

### Turn off the Bluetooth tips

When a Bluetooth microphone is your active input, EnviousWispr can show a **Bluetooth mic detected** reminder at most once per launch. You can switch off the launch reminder while keeping the Bluetooth guide accessible in Settings.

1. **Open Microphone settings.** Go to **Dictation Settings** > **Microphone**.
2. **Open the Bluetooth guide.** Under **Using a Bluetooth microphone?**, click **Learn more**.
3. **Disable the launch reminder.** Switch off **Show Bluetooth tips**.

The **Show Bluetooth tips** switch turns off immediately, stopping the once-per-launch card while leaving the guide itself available under **Learn more**.

While the **Bluetooth mic detected** card is on screen, its **Got it** and **Adjust settings** buttons are also near the top of the EnviousWispr menu bar menu. To reach that menu with the keyboard, press **Control-F8** (or **Fn-Control-F8**) to focus the status menus, move to the EnviousWispr icon, and open its menu. With VoiceOver, press **VO-M-M**.

### My headset disconnected during a recording

If your Bluetooth headset disconnects mid-take, EnviousWispr tries to transcribe the audio it captured before the disconnect instead of discarding the recording.

### Dictation is less accurate on my headset

Bluetooth headset microphones capture lower-bandwidth audio than your Mac's built-in microphone or a wired USB microphone. For long or important dictations, choosing your Mac's built-in microphone or a wired mic gives the speech engine cleaner audio.
