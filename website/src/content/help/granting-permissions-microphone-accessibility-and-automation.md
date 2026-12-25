---
title: "Granting Permissions (Microphone, Accessibility, and Automation)"
description: "The macOS permissions EnviousWispr asks for, and what each one is used for."
category: "getting-started"
section: "Basics"
order: 5
keywords: ["permissions", "permission", "allow", "access", "microphone access", "accessibility", "privacy settings", "system settings", "grant", "it is asking for permission", "blocked", "denied", "request access"]
related: ["accessibility-permission-not-working", "paste-not-working"]
updated: 2026-12-25
deflection: "can_resolve"
---
EnviousWispr needs Microphone permission to record your voice and Accessibility permission to hear a single-modifier keybind and paste finished text into other apps. Automation is a rare fallback that macOS asks for only when standard pasting fails.

| Permission | Required? | What it does | Where to check it |
|---|---|---|---|
| **Microphone** | Required | Lets EnviousWispr hear your voice when you dictate | **App Settings** > **Permissions** |
| **Accessibility** | Needed for single-modifier keybinds and auto-paste | Recognizes keys like Right Option or Globe on their own, and pastes text at your cursor | **App Settings** > **Permissions** |
| **Automation (System Events)** | Optional backup | Fallback paste method when normal pasting fails inside a specific app | **System Settings** > **Privacy & Security** > **Automation** |

Setup asks for **Microphone** and **Accessibility** before the practice dictation at the end, so most people grant both there. The **Permissions** tab of **App Settings** always shows the current status of each permission. The **Privacy** tab beside it holds switches for usage metrics and crash reports, which are EnviousWispr settings rather than macOS permissions. See [What Data Is Collected](/help/what-data-is-collected/).

### EnviousWispr can't hear me: allow the microphone

Microphone permission lets EnviousWispr hear your voice while you dictate. If microphone access is off, grant access from EnviousWispr:

1. **Open Permissions.** Go to **App Settings** > **Permissions** inside EnviousWispr.
2. **Request Microphone access.** Under **Microphone**, click **Request Access**. If you said no earlier, this button opens System Settings for you.
3. **Turn EnviousWispr on in System Settings.** In **System Settings** > **Privacy & Security** > **Microphone**, switch EnviousWispr on.

During Setup, the **Microphone** row shows **Continue** when microphone access has never been requested, and **Open Settings** if access was denied earlier. If access still shows as off after you switch it on in System Settings, quit and reopen EnviousWispr.

You will know it worked when you hold your keybind and the meter on the recording pill moves as you speak. If it still stays flat, see [Empty or Missing Transcription](/help/empty-or-missing-transcription/).

### My keybind does nothing, or text is not pasting: allow Accessibility

Accessibility permission lets EnviousWispr recognize a modifier key used on its own as your keybind, such as the default Right Option or Globe, and place finished text directly into the app you are using.

1. **Open Accessibility settings.** In Setup, allow the microphone first, then click **Open Settings** under **Accessibility** (or **Open again** if shown). After Setup, open **App Settings** > **Permissions** and check the **Accessibility** row.
2. **Follow the steps for your macOS version.** [Accessibility Permission Not Working](/help/accessibility-permission-not-working/) has the exact steps for your macOS version and each state of the **Accessibility** row.

You will know it worked when your keybind starts a recording and your next dictation lands in the text box on its own.

Without this permission, a modifier key used on its own as a keybind, such as Right Option or Globe, does not respond. Other supported key combinations still start dictation, and EnviousWispr copies your text to the clipboard instead and tells you it has done so; press Cmd+V to paste it yourself. If the switch is on in System Settings but nothing pastes, see [Accessibility Permission Not Working](/help/accessibility-permission-not-working/).

### macOS asks if EnviousWispr can control System Events

This is the Automation permission. It is a backup, requested only when the usual ways of pasting fail inside a particular app. Click **OK** to allow it. To change your answer later, open **System Settings** > **Privacy & Security** > **Automation**.

Declining is fine, because most apps never need it.

### Does my keybind need a permission?

A modifier key used on its own, such as Right Option or Globe, needs Accessibility. Other supported recording keybinds can start dictation without it. Pasting the finished text into another app still needs Accessibility.
