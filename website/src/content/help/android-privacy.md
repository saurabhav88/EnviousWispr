---
title: "Privacy on Android"
description: "What stays on your phone with EnviousWispr for Android, what goes to a cloud provider if you choose one, and what usage and crash reports contain."
category: "android"
section: "Using EnviousWispr on Android"
order: 9
keywords: ["android privacy", "does my voice leave my phone", "audio uploaded android", "android usage reports", "android crash reports", "cloud polish privacy android", "feedback android", "detailed log", "contacts import privacy"]
related: ["android-ai-polish", "android-accessibility-access"]
updated: 2026-12-26
deflection: "never_intervene"
---
Your voice stays on your phone. EnviousWispr for Android transcribes speech on the device, and audio never leaves it. You can read the same disclosures inside the app from the navigation drawer under **Privacy**.

### What stays on your phone

- **Audio and History.** Your recorded audio and **History** entries stay on your phone.
- **Local AI polish.** With **AI Polish** set to **Off** or **This phone** (**S1-mini** or **EG-1 Micro**), your dictated words stay on your phone.
- **Self-Learning Dictionary.** If you turn on **Self-Learning Dictionary**, EnviousWispr may briefly read text in the same field after you dictate to spot a correction, saves the learned spelling on your phone, and keeps field text and learned words out of usage reports.
- **Contacts import.** When you choose **Import from Contacts** in **Dictionary**, EnviousWispr reads contact names on your phone to show a preview and saves them only after you tap **Add 1 name** or **Add [number] names**. Your address book is never uploaded to Envious Labs.
- **Detailed log (Developer options).** If you turn on **Detailed log**, it keeps what you dictate in a local file on your phone. Turning it off stops new logging, while earlier logs stay on your phone until later logging overwrites them or you uninstall the app. Any copy you shared stays in the app you shared it to.

### What goes to a cloud provider

If you choose **Cloud** polish under **AI Polish** with your own API key, your dictated text and up to 50 saved custom words, along with any aliases for those words (including any names imported from Contacts), go directly to that provider (**OpenAI**, **Gemini**, or **Claude**) as spelling hints. If you still use a self-hosted server configured in an earlier version, the same text and spelling hints go directly to that server. They do not pass through Envious Labs, and your audio still stays on your phone.

### What usage and crash reports contain

EnviousWispr sends limited usage reports to PostHog and crash reports to Sentry (both stored in the United States) so problems can be found and fixed. Reports can include:

- Whether a dictation finished, how long each step took, which settings are on, and which app the words went to.
- When a dictation tries to use Bluetooth earbuds: their make (never their name), how they connected, how loud their microphone got while the app waited for it, and whether a call or another app was using a microphone.
- Limited campaign labels and install timing from Google Play to understand how people find the app.
- Whether auto-paste is on and connected, its recorded stop status, the app's most recent recorded exit reason and approximate age, whether the accessibility shortcut is assigned, and the app's battery and background status.
- When the app fails, a crash report that can include the technical location in the code where it failed.

Automatic reports never include audio, dictated words, names you enter, file contents, or API keys. A random installation ID distinguishes one install from another and is not an account. PostHog may derive an approximate city or region from the network connection, while EnviousWispr never reads your phone's location.

### Feedback you choose to send

**Send feedback** (the bug icon at the top of the app) sends only the message you choose to submit and an optional reply email to Envious Labs through Sentry. You can attach and preview technical diagnostics first. No audio, dictated words, API keys, or detailed local logs are attached.

The feedback report can link to earlier usage reports from the same install, even when you exclude diagnostics. Drafts and waiting reports stay on your phone until sent.

Read the full [privacy policy](/privacy-policy/).
