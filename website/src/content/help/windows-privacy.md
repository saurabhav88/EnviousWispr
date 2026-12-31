---
title: "Privacy on Windows"
description: "What stays on your PC, what cloud polish sends when you choose it, and how to turn off usage metrics and crash reports."
category: "windows"
section: "Getting Started on Windows"
order: 4
keywords: ["windows privacy", "does it send my voice", "what stays on my pc", "cloud polish windows", "telemetry windows", "crash reports windows", "usage metrics windows", "use what's on screen windows"]
related: ["windows-setup", "windows-updates-and-removal"]
updated: 2026-12-30
deflection: "never_intervene"
---
On Windows, your voice turns into text right on your PC, and your audio is never sent to us or anyone else.

### What stays on your PC

Your recordings, History, Dictionary, snippets, meetings and settings are saved on your PC. EG-1 polish and Ollama models you downloaded also run on your PC. Your keys are kept in Windows Credential Manager.

### What cloud polish sends

Cloud polish is off until you choose a provider. That provider then gets the text to polish, our cleanup instructions, the name of the model, and your language or translation setting. It can also get the name of the program you were dictating into. This happens when you dictate, when a dictation is recovered, when you polish a History entry again, and when you transcribe a file with polish on. A hosted Ollama model gets the text through the Ollama app on your PC.

The provider does not get your audio, your word list, or what the app read from your screen. The text of your snippets stays hidden from the provider.

### What we receive

- **Usage metrics:** counts, timings and settings, with a random ID.
- **Crash reports:** crashes and certain errors, along with where in the code they happened and app and system details.
- **Feedback:** your message and your email address if you type one. If you leave that option on, it also sends app and system details, some setting choices and recent event codes. The app removes email addresses, user names in file paths and keys that it recognizes from the message.

None of the automatic reports contain your audio or your words. Both reports are on by default. Turn either one off in **App Settings** under **Privacy**. **Share usage metrics** stops right away. **Send crash reports** stops after you restart the app.

Read the full details in the [privacy policy](/privacy-policy/#windowsapp).
