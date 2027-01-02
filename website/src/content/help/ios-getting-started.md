---
title: "Set Up EnviousWispr on iPhone (TestFlight)"
description: "Pre-release TestFlight guide for installing EnviousWispr on iPhone, enabling the keyboard and Allow Full Access, and using the Action button or Voice note widget."
category: "ios"
section: "Getting Started on iPhone"
order: 1
keywords: ["iphone setup", "ios setup", "testflight", "iphone keyboard", "enable keyboard ios", "allow full access", "action button", "control center", "voice note widget", "iphone dictation"]
related: ["ios-ai-polish", "ios-privacy-and-keyboard-access"]
updated: 2027-01-01
deflection: "never_intervene"
---
EnviousWispr for iPhone is in active pre-release development on TestFlight and is not yet on the App Store. It runs on iPhone with iOS 26.0 or later, transcribes your speech on-device so your audio stays on your device, and includes a full typing keyboard alongside voice dictation.

### Walk through first setup

When you open the TestFlight build for the first time, three steps get dictation working across your apps:

1. **Allow the microphone.** Tap **Continue** to grant microphone access so EnviousWispr can hear your voice. If you denied access earlier, tap **Open Settings** and turn on **Microphone** for EnviousWispr.
2. **Turn on the keyboard and Full Access.** Tap **Open Settings**, open **Keyboards**, turn on **EnviousWispr**, and then turn on **Allow Full Access** and tap **Allow**. If Settings opens on its main page, go to **Apps** > **EnviousWispr**, or open **Settings** > **General** > **Keyboard** > **Keyboards**.
3. **Practice with the keyboard.** In the practice message screen, hold the globe key and choose **EnviousWispr**. If your speech language files are not downloaded yet, tap **Download** above the field, then tap the microphone key above the letters, speak, and tap the check when you finish.

You can switch languages or download up to three speech languages later under **Settings** > **Speech language**.

### Dictate with the keyboard

EnviousWispr includes a complete typing keyboard (letters, numbers, emoji, swipe typing, suggestions, and English autocorrect) with a dictation strip above the keys.

- **Tap or hold to talk.** Tap the microphone above the letters and tap the check when done, or hold the microphone while you speak and let go.
- **Words that wait for you.** If you switch apps or text fields while a dictation finishes, your words wait in the keyboard strip behind an **Insert** button so they do not land in the wrong field.
- **Typing toggles.** Open **Settings** > **Typing** to turn **Autocorrect**, **Automatic capitals**, **Double space period**, or **Key vibration** on or off. Key vibration starts off and needs **Allow Full Access**.
- **System keyboard limits.** Password fields and some phone number fields switch to Apple's keyboard, and some apps allow only Apple's keyboard.

### Dictate from anywhere without the keyboard

You can also dictate when the EnviousWispr keyboard is not open:

| Way to start | How to set it up | Where your words go |
|---|---|---|
| **Action button** | Open **Settings** > **Action Button**, swipe to **Controls**, and pick **Dictate**. | Copied to your clipboard and ready in the keyboard strip. |
| **Control Center** | Swipe to open Control Center, tap **+**, tap **Add a Control**, and pick **Dictate**. | Copied to your clipboard and ready in the keyboard strip. |
| **Voice note widget** | Hold an empty spot on your Home Screen, tap **Edit**, tap **Add Widget**, and pick **EnviousWispr**. | Streams live words as you speak and saves a tidy note directly in the widget. |

You can stop an out-of-app recording from the Dynamic Island or Lock Screen, or open **Settings** > **Dictate from anywhere** inside the app for interactive setup steps.

### Dictionary, Snippets, and History

- **Dictionary and Snippets.** Open the **Dictionary** tab and switch between **Words** and **Snippets**. Use the **Import or export** menu to import `.json`, `.csv`, or `.txt` files, paste lists, or export JSON files to move words and snippets between your Mac and iPhone.
- **History.** The **Home** tab stores your dictations locally with **Search your history**, a copy button on each card, and retry for recordings that could not finish (kept for up to seven days). Each device stores its own history, dictionary, and snippets locally, with no cross-device sync.

### How you know it worked

In any app, holding the globe key switches to the EnviousWispr keyboard, tapping the microphone shows **Listening** in the top strip, and your cleaned words insert at the cursor when you tap the check.
