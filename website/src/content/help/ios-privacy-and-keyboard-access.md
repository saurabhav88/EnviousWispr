---
title: "Privacy and Full Access on iPhone"
description: "Why EnviousWispr asks for Allow Full Access on iPhone, what stays on your device, how Words it learns works, and how TestFlight tester builds differ from App Store builds."
category: "ios"
section: "Using EnviousWispr on iPhone"
order: 3
keywords: ["iphone privacy", "allow full access", "does my voice leave my phone", "words it learns", "learn words i fix", "testflight privacy", "ios backup", "keyboard privacy"]
related: ["ios-getting-started", "ios-ai-polish", "privacy-overview"]
updated: 2027-01-01
deflection: "never_intervene"
---
Your audio stays on your device. EnviousWispr for iPhone transcribes speech on your iPhone and never sends voice recordings to Envious Labs or any AI provider. You can read the same disclosures inside the app under **Settings** > **Help and privacy**.

### Why Allow Full Access is needed

Apple requires **Allow Full Access** for a custom keyboard to record from the microphone, vibrate keys, save dictations to shared app storage, learn words you fix, or run AI polish.

- **What it never does.** EnviousWispr never uses **Allow Full Access** to log or transmit what you type to Envious Labs.
- **What works without it.** Typing on the keyboard works without Full Access, and **Dictate** inside the main EnviousWispr app works without it.

### What stays on your iPhone

- **Audio recordings.** Your voice is transcribed locally on your iPhone. Each recording is deleted once the finished dictation is saved to your history or when you cancel. If transcription fails, the recording can stay for up to seven days so you can retry from **Home**, and is cleared during cleanup after seven days.
- **History, Dictionary, and Snippets.** Everything stays on your iPhone until you delete it or remove the app. There is no account and no cross-device sync. If you back up your iPhone, device backups can include your text, dictionary, and snippets; EnviousWispr asks iOS to leave audio recordings out of backups (iOS treats backup exclusion as guidance rather than a guarantee).
- **Cursor context.** To suggest and autocorrect typed words, match names near your cursor, format letter greetings and sign-offs, and fit dictation into your sentence, the keyboard reads text near the cursor and selected text on-device only. It keeps no record of typed text and does not send cursor text to cloud polish providers.
- **On-device AI polish.** With **AI polish** set to **Off** or **EG-1**, dictated words stay on your iPhone.

### Words it learns

When **Allow Full Access** and **Learn words I fix** are on under **Settings** > **Words it learns**, correcting a misheard name right after keyboard dictation can save your spelling (and what was heard) to your local **Dictionary** and show an **Undo** chip in the strip.

- After two **Undo** taps on the same fix, the keyboard stops learning that fix automatically.
- You can turn **Learn words I fix** off, clear learned blocks in **Settings** > **Words it learns**, or delete any saved word in **Dictionary**.
- If you enable cloud AI polish with your own API key, matching dictionary entries (including learned words and their **Heard as** spellings) go with the matching dictation to that provider.

### TestFlight pre-release builds vs. App Store builds

Invited TestFlight tester builds and public App Store builds behave differently:

- **Invited TestFlight builds.** Tester builds clearly disclose in **Settings** > **Help and privacy** that they send dictated text (before and after AI polish), any expanded snippet text, and iPhone diagnostics to Envious Labs for testing (words are deleted after 30 days; audio is never sent), plus crash and freeze reports without dictated words. Apple can also share crash reports if you opt in through iOS or TestFlight.
- **App Store builds.** Public builds omit all tester reporting code and include no ads or tracking. Downloading **EG-1** fetches the model from Cloudflare (`models.enviouswispr.com`), where standard web request logs include your IP address at the server layer.

Read the full [privacy policy](/privacy-policy/#iphoneapp).
