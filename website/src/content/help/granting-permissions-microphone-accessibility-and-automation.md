---
title: "Granting Permissions (Microphone, Accessibility, and Automation)"
description: "The macOS permissions EnviousWispr asks for, and what each one is used for."
category: "getting-started"
section: "Basics"
order: 5
keywords: ["permissions", "permission", "allow", "access", "microphone access", "accessibility", "privacy settings", "system settings", "grant", "it is asking for permission", "blocked", "denied", "request access"]
related: ["accessibility-permission-not-working", "paste-not-working"]
updated: 2026-12-21
deflection: "can_resolve"
---
EnviousWispr listens to your microphone and types into other apps, so macOS asks you to grant it permissions first. Microphone is required. Accessibility is needed for a modifier key used on its own as a keybind, such as the default Right Option or Globe, and for pasting. Automation is needed only in rare cases. Setup asks for Microphone and Accessibility before the practice dictation at the end, so most people grant both there.

The **Permissions** tab of **App Settings** always shows the current status of each one. The **Privacy** tab beside it has the switches for usage data and crash reports. Those are EnviousWispr settings, not macOS permissions. See [_What Data Is Collected_](/help/what-data-is-collected/).

### EnviousWispr can't hear me: allow the microphone

This permission lets EnviousWispr hear your voice while you dictate. Setup asks for it. If you skipped the prompt, ask again from EnviousWispr:

1. Open **App Settings** > **Permissions**.
2. Under **Microphone**, click **Request Access**. If you already said no, this button opens System Settings for you.
3. In **System Settings** > **Privacy & Security** > **Microphone**, switch EnviousWispr on.

During Setup, the **Microphone** row does the same: if you said no earlier, its button reads **Open Settings** and opens that page. If access still shows as off after you switch it on, quit and reopen EnviousWispr.

You will know it worked when you hold your keybind and the meter on the recording bar moves as you speak. If it still stays flat, see [_Empty or Missing Transcription_](/help/empty-or-missing-transcription/).

### My keybind does nothing, or text is not pasting: allow Accessibility

This permission lets EnviousWispr recognize a modifier key used on its own as your keybind. It also lets EnviousWispr place finished text directly into the app you are using. In Setup, allow the microphone first, then click **Open Settings** under **Accessibility** (**Open again** if shown). After Setup, open **App Settings** > **Permissions** and check the **Accessibility** row. [_Accessibility Permission Not Working_](/help/accessibility-permission-not-working/) has steps for your macOS version and each state of that row.

You will know it worked when your keybind starts a recording and your next dictation lands in the text box on its own.

Without this permission, a modifier key used on its own as a keybind, such as Right Option or Globe, does not respond. Other supported keybinds still start dictation, and EnviousWispr copies your text to the clipboard instead and tells you it has done so; you paste it yourself with Cmd+V. If the switch is on but nothing pastes, see [_Accessibility Permission Not Working_](/help/accessibility-permission-not-working/).

### macOS asks if EnviousWispr can control System Events

This is the Automation permission. It is a backup, requested only when the usual ways of pasting fail inside a particular app. Click **OK** to allow it. To change your answer later, open **System Settings** > **Privacy & Security** > **Automation**.

Declining is fine, because most apps never need it.

### Does my keybind need a permission?

A modifier key used on its own, such as Right Option or Globe, needs Accessibility. Other supported recording keybinds can start dictation without it. Pasting the finished text into another app still needs Accessibility.
