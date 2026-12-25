---
title: "API Key Security"
description: "Where EnviousWispr keeps your API key, who can read it, and how to remove it."
category: "privacy-and-security"
section: "Privacy"
order: 4
keywords: ["api key", "chatgpt sign-in", "where is my key stored", "keychain", "secret", "token", "is my key safe", "billing", "remove api key", "delete api key", "revoke key", "clear key"]
related: ["using-your-chatgpt-plan-for-ai-polish", "choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini"]
updated: 2026-12-25
deflection: "can_resolve"
---
An API key is a private password that lets EnviousWispr use your own account with OpenAI, Gemini or Claude to polish your dictation. This page covers where that key is kept and how to take it back out. The on-device options, EG-1, Apple Intelligence and S1-mini, need no key at all. Neither does OpenAI when you [use your ChatGPT plan](/help/using-your-chatgpt-plan-for-ai-polish/); that sign-in is kept in the Keychain too.

### Where is my API key stored?

Your key goes into the macOS Keychain, the same place the system keeps your other passwords. It is protected by your login and encrypted at rest, and no other user account on the Mac can read it.

If you used an early version of EnviousWispr, your key may have started out in an older file store. The app moves the key into the Keychain the next time it is used, and clears the old file afterwards.

### Does my API key leave my Mac?

Your key goes nowhere except the provider you chose, where it proves the request is yours.

- It is never written to logs.
- It is never included in usage or crash data.

After setup, EnviousWispr checks the saved key for the cloud provider you use for AI Polish each time the app starts, and the key for meeting summaries once EnviousMeet is set up. If you use OpenAI with your ChatGPT plan, there is no key to check. The check asks your provider for its model list and, when that answer is usable, sends a small test request to the model you chose, so it can tell you if the key has stopped working. The check goes only to your provider, never to Envious Labs.

### How do I remove my API key?

1. **Open AI Polish.** Click **AI Polish** in EnviousWispr, and turn on **Enable AI Polish** if it is off.
2. **Choose your provider.** Click **Change**, then select the cloud provider whose key you want to remove. For OpenAI, also choose **API key** on the card.
3. **Remove the saved key.** Click **Remove key…**, then click **Remove key** to confirm. The field clears and the stored key is removed from your Keychain.

### How do I revoke my API key?

You can revoke the key from your provider's own dashboard at any time. That takes effect immediately, whatever EnviousWispr does.
