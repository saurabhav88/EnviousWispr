---
title: "The Bubble Does Not Appear on Android"
description: "What to check when the EnviousWispr floating bubble does not show beside the keyboard."
category: "android"
section: "Fixing Problems on Android"
order: 5
keywords: ["bubble not showing", "bubble disappeared", "no bubble android", "floating button missing", "bubble hidden", "where it appears", "show on password boxes", "hide in an app", "show again", "split screen bubble", "android bubble gone", "drop to hide", "lock screen"]
related: ["android-accessibility-access", "android-starting-a-dictation", "android-phone-requirements"]
updated: 2026-12-25
deflection: "never_intervene"
---
The floating bubble appears only when a compatible text box is focused and Android's Accessibility access for EnviousWispr is connected. Work through these checks in order.

1. **Tap into a compatible text box.** The bubble appears only when an editable field has focus. Tap directly into the message or search field you want to dictate into; in split screen, the window containing that text box must be active. The floating button never shows on the lock screen.
2. **Check Where it appears in Appearance.** Open EnviousWispr's navigation drawer, tap **Appearance**, and scroll to **Where it appears**. If the app you are using is listed as **Floating button hidden here**, tap **Show again**. If you are in a password or PIN field, the bubble stays hidden unless you turn on **Show on password boxes**.
3. **Check Accessibility access on Permissions.** Open the navigation drawer and tap **Permissions**. If it shows **Auto-paste was switched off** or **Auto-paste is not connected**, follow the recovery steps in [Accessibility Access on Android](/help/android-accessibility-access/). The bubble cannot appear until the service is connected. See [Privacy on Android](/help/android-privacy/) for how on-device field handling and reports work.
4. **Open a different text box if you hid the bubble manually.** Dragging the bubble onto **Drop to hide** hides it for the current text box. Tap into another field, and the bubble returns.
5. **Check phone support.** If EnviousWispr shows **This phone isn't supported**, dictation and model downloads are disabled on that device, and tapping the bubble shows **EnviousWispr isn't supported on this phone** instead of recording. See [Which Android Phones Are Supported](/help/android-phone-requirements/).

### Start without the bubble

Hiding the floating bubble only hides the button itself. You can still start a dictation by pressing the **side button** twice, tapping the **Quick Settings** tile, or tapping the microphone button inside EnviousWispr. When started outside an active text box, your finished words go to the clipboard (when **Auto-copy to clipboard** is on) or to **History**.

### How you know it worked

Tap into a standard text box in another app and wait a moment: the floating bubble appears beside the keyboard edge.
