---
title: "Accessibility Access on Android"
description: "Why EnviousWispr asks for Android's Accessibility access, how to turn it on, and how to fix auto-paste when it switches off."
category: "android"
section: "Getting Started on Android"
order: 2
keywords: ["android accessibility", "accessibility permission android", "auto-paste switched off", "auto-paste not connected", "accessibility shortcut", "turn on accessibility android", "installed apps", "downloaded apps"]
related: ["android-setup", "android-text-did-not-land", "android-bubble-not-showing"]
updated: 2026-12-25
deflection: "never_intervene"
---
EnviousWispr uses Android's Accessibility access to find the text box you are typing in, show the floating bubble beside it, and insert your words after you start a dictation. Without this access, there is no floating bubble, and your finished words go to the clipboard or **History** instead of straight into the app.

### What the access is used for

With Accessibility access on, EnviousWispr reads the focused text box, the cursor position, and which app you are using so it can insert your words in the right place and verify that they arrived. Field text and cursor position stay on your phone and are never sent to Envious Labs.

Usage reports can include which app you were typing in, whether insertion succeeded, how long it took, whether auto-paste is on and connected, its recorded stop status, and whether the accessibility shortcut is assigned. EnviousWispr is a general dictation app: it only inserts text after you start a dictation and does not operate your phone on its own. See [Privacy on Android](/help/android-privacy/) for full reporting details and [Which Android Phones Are Supported](/help/android-phone-requirements/) for device support.

### Turn it on

EnviousWispr shows a consent explanation first. Tap **Agree**, then follow the on-screen guide.

1. **Open Android Settings.** Tap **Open Settings** in the guide.
2. **Find EnviousWispr.** On a Samsung phone, tap **Installed apps**, then **EnviousWispr**. On other phones, look for EnviousWispr under **Downloaded apps** or **Installed services** in Accessibility.
3. **Turn on the service.** Switch EnviousWispr on, review the access description Android shows, and tap **Allow**. Note that Android's "full device access" notice is standard for accessibility apps.
4. **Leave the shortcut off.** Android also offers an EnviousWispr accessibility shortcut. Leave that shortcut switched off, because tapping its floating button turns auto-paste off.
5. **Return to EnviousWispr.** Switch back to EnviousWispr from Recents or the app icon.

You know it worked when **Accessibility** shows **Granted** during setup, or when **Auto-paste access** under **Permissions** shows a green status indicator and says **Ready for side-button dictation**.

### Auto-paste was switched off

If **Permissions** in Settings shows **Auto-paste was switched off**, EnviousWispr's Accessibility access turned off. This can happen when the app is stopped or when the EnviousWispr accessibility shortcut is used.

**Turn the shortcut off and the service back on.** Tap **Accessibility settings** on the notice card, turn off the EnviousWispr accessibility shortcut, and switch the EnviousWispr service back on.

### Auto-paste is not connected

If **Permissions** shows **Auto-paste is not connected**, the service is turned on in Android Settings but is not responding.

**Reconnect the service.** Tap **Accessibility settings**, switch EnviousWispr off, and switch it back on. If Android keeps stopping it in the background, tap **App info** on the notice card and set battery use to unrestricted.

### Turn the access off

You can switch Accessibility access off at any time under **Accessibility** in Android Settings. EnviousWispr keeps working without it, and your finished words go to the clipboard (when **Auto-copy to clipboard** is on) or to **History**.
