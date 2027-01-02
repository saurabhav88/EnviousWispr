---
title: "AI Polish and Speech Cleanup on iPhone"
description: "Configure deterministic speech cleanup, on-device EG-1 Micro polish, or your own OpenAI, Gemini, or Claude key in EnviousWispr for iPhone."
category: "ios"
section: "Using EnviousWispr on iPhone"
order: 2
keywords: ["iphone ai polish", "eg-1 ios", "eg-1 micro iphone", "clean up my words", "say punctuation", "casual mode", "openai key iphone", "gemini key iphone", "claude key iphone", "keep model in memory"]
related: ["ios-getting-started", "ios-privacy-and-keyboard-access"]
updated: 2027-01-01
deflection: "never_intervene"
---
EnviousWispr for iPhone runs Apple's on-device speech recognition first, then optionally cleans up and polishes your words before inserting them. Open the **AI polish** tab to pick how your text is handled.

### Choose an AI polish option

| Option | Where words are polished | Internet needed | Notes |
|---|---|---|---|
| **Off** | No AI model runs. | No | Deterministic cleanup still runs if **Clean up my words** is enabled. |
| **EG-1** | On your iPhone (`EG-1 Micro`, about 600 MB download). | No, after download | Free on-device model under the EG-1 Community Model License. |
| **With your own key** | OpenAI, Gemini, or Claude under your API key. | Yes | Off until you save a key, choose a model, and tap **Turn on**. |

### Polish on your iPhone with EG-1

Under **EG-1**, tap **Download** to fetch the on-device model over Wi-Fi (or turn on **Download on cellular** on the **AI polish** tab).

- **Where EG-1 runs.** EG-1 polishes dictations started in the app, the Voice note widget, Control Center, and the Action button. It also runs inside the keyboard extension on iPhones with enough available keyboard memory; on iPhones without enough headroom, the keyboard inserts deterministically cleaned words instead.
- **Keep model in memory.** Choose **Unload right away**, **1 minute**, **5 minutes**, or **Keep loaded in app** to balance memory use against startup delay between dictations in the app.
- **Remove EG-1.** Tap **Remove EG-1** at any time to free storage while keeping dictation working.

### Polish in the cloud with your own key

1. **Select a provider.** Under **With your own key**, choose **OpenAI**, **Gemini**, or **Claude**.
2. **Save your key.** Paste your API key and tap **Save key**. Your key stays in this iPhone's Keychain and is sent only to that provider.
3. **Choose a model and turn it on.** Pick a **Model**, tap **Turn on**, and confirm the prompt explaining what is sent.

When cloud polish is active, each dictation's text and up to 50 matching entries from your **Dictionary** (along with their **Heard as** spellings) go directly to the provider you chose, never through Envious Labs. Very short dictations and the text of your snippets are not sent, and your audio stays on your device. Before deleting EnviousWispr from your iPhone, tap **Remove key** first because iOS Keychain can keep keys after an app is removed.

### Deterministic cleanup switches

Scroll to the bottom of the **AI polish** tab for fast on-device cleanup controls that run even when AI polish is **Off**:

- **Clean up my words.** Removes filler words such as um and uh and tidies numbers. Turn this off to keep raw speech output when AI polish is **Off**.
- **Say punctuation.** Turns spoken punctuation such as comma into marks.
- **Casual mode.** Leaves off the final period.

### How you know it worked

Your active selection on the **AI polish** tab shows a checkmark, cloud providers display **AI polish is on**, and you can test a sample phrase with **Polish this** under **Try it** before dictating in another app.
