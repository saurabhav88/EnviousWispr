---
title: "Privacy Overview"
description: "What stays on your Mac, and when the app uses the network."
category: "privacy-and-security"
section: "Privacy"
order: 1
keywords: ["privacy", "private", "is it private", "does it spy", "does it send my text anywhere", "data", "offline", "internet", "cloud", "tracking", "who can see my dictation", "does it need internet", "works offline", "send feedback privacy", "reads my screen", "Notion", "meeting notes"]
related: ["what-data-is-collected", "ai-polish-and-cloud-data"]
seeAlso: "on-device-vs-cloud-dictation-privacy"
updated: 2026-12-27
deflection: "show_but_always_send"
---
EnviousWispr is a free dictation app for macOS (see also [Privacy on Windows](/help/windows-privacy/) and [Privacy on Android](/help/android-privacy/)). Your voice becomes text on your own Mac, and your audio stays on your device. There is no account and nothing to sign up for, so there is no cross-device sync: each device keeps its own history and dictionary locally.

## Does my dictation stay on my Mac?

Your audio, yes, always. It is turned into text on your Mac and never sent anywhere. Your dictation text stays on your Mac too when you use on-device polish or no polish.

- **Cloud AI Polish.** When you choose a cloud polish provider, that provider receives your dictation text directly. The request can also include the app you dictated into, custom words and spellings you added yourself, and the language you locked for dictation or chose for translation.
- **EnviousMeet summaries.** Summaries have a separate engine choice. EG-M, Apple Intelligence, and local Ollama models keep the summary on your Mac.
- **Cloud meeting summaries.** A cloud summary engine receives the meeting transcript, your notes, any optional **About you** details you added, and meeting details. If you leave **Your name** blank, a cloud summary can still include your name from the matched calendar invite or, if that gives none, from your macOS account. Turning off dictation's AI Polish does not turn off cloud summaries.

- **What's on your screen.** With **Use what's on screen** and AI Polish on, EnviousWispr reads the window you dictate into to format emails and spell names. This runs on your Mac without taking screenshots, and the screen text is never sent to Envious Labs or added to an AI provider request. A corrected name becomes part of the text you paste, and a saved name can appear in later dictations, including ones you send to cloud polish. See [What Data Is Collected](/help/what-data-is-collected/#what-stays-on-my-mac).
- **Meeting notes you send.** Notes go straight from your Mac to Obsidian, Notion or Apple Notes only if you connect one. Envious Labs never receives them. Notion stores its pages on its servers, and synced Obsidian vaults and iCloud Notes folders sync as usual.
- **Offline use.** Recording, transcribing, and pasting need no internet connection once the speech model has downloaded. All four speech models run on your Mac.
- **Local History.** Your dictations and transcripts are saved in your user folder. Envious Labs, the company that makes EnviousWispr, never receives a copy.
- **Open source.** You can read the code. EnviousWispr is open source, so every claim on this page can be checked against it.

## When does EnviousWispr use the internet?

The app connects to the internet only for specific tasks.

- **Updates and downloads.** The app checks for new versions and downloads its speech and AI models. Some parts download by themselves, after setup or after an update.
- **Anonymous usage and crash data.** Both are on by default, and you can turn either one off in **App Settings** > **Privacy**. They report which app and macOS versions were involved in a problem, and never what you said. See [What Data Is Collected](/help/what-data-is-collected/).
- **Cloud AI Polish or meeting summaries, only if you choose them.** If you pick OpenAI, Gemini, Claude, or one of Ollama's hosted models, the text for that task goes to that company under your own account with them. For meeting summaries, that includes your notes and meeting details, such as calendar information when available. Your audio never goes. See [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/).
- **Meeting notes to Notion, only if you connect it.** The note goes to your Notion account. See [EnviousMeet: Record a Meeting](/help/enviousmeet-record-a-meeting/).
- **Send Feedback, only when you press Send.** Your report goes to Envious Labs if you choose to send it after any help suggestions. In recent versions, pressing Send also sends the text of your message (never your email address or diagnostics) through enviouswispr.com to an AI service that looks for matching help pages. See [Sending Feedback From the App](/help/sending-feedback/).

## Where does my text go with each AI Polish option?

It depends on the option you select in settings.

| Polish option | Where your text goes |
| :--- | :--- |
| Apple Intelligence | Stays on your Mac |
| EG-1 | Stays on your Mac |
| S1-mini | Stays on your Mac |
| An Ollama model you downloaded | Stays on your Mac |
| An Ollama hosted model | To Ollama's servers |
| OpenAI | To OpenAI |
| Gemini | To Google |
| Claude | To Anthropic |

Ollama appears on both sides of that line, so check which kind of model you picked.
