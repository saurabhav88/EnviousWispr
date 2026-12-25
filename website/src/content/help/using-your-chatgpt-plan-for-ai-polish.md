---
title: "Using Your ChatGPT Plan for AI Polish"
description: "How to polish with your ChatGPT Plus or Pro plan instead of an API key, what counts toward your plan, and what happens at the limit."
category: "ai-polish"
section: "Polish"
order: 8
keywords: ["chatgpt plan", "switch chatgpt account", "use another account", "different chatgpt account", "chatgpt plus", "chatgpt pro", "chatgpt subscription", "sign in with chatgpt", "continue with chatgpt", "log in to chatgpt", "use chatgpt without api key", "plan limit reached", "manage usage", "sign out of chatgpt", "sign in again", "signed out of chatgpt", "sign-in did not finish", "plan use is off"]
related: ["choosing-an-ai-provider-none-apple-intelligence-ollama-openai-gemini", "ai-polish-and-cloud-data", "api-key-security"]
updated: 2026-12-25
deflection: "can_resolve"
---
If you pay for ChatGPT Plus or Pro, EnviousWispr can use that plan to polish your text with OpenAI. You sign in once and do not need an API key. You need version 2.6.4 or later.

### How do I sign in with ChatGPT?

1. **Open the OpenAI card.** Go to **AI Polish**, turn on **Enable AI Polish** if it is off, click **Change**, and choose **OpenAI**.
2. **Choose ChatGPT plan.** The card has two choices, **ChatGPT plan** and **API key**. On a new install, **ChatGPT plan** is already selected. If you updated from an earlier version, or saved an OpenAI key during setup, **API key** is selected until you change it.
3. **Click Continue with ChatGPT.** Your browser opens OpenAI's sign-in page. Sign in there and allow EnviousWispr to use your plan.
4. **Check the card.** EnviousWispr comes back to the front and the card shows the account you signed in with, by its email address when OpenAI provides it. When it says **Ready**, OpenAI can polish your next dictation. If the card also warns that your model is not available, choose another model from the menu.

If you closed the browser page by accident, click **Open browser again**. If the card says **Sign-in did not finish.**, click **Try again**.

### Where does my plan work?

One sign-in covers everything in EnviousWispr that can use OpenAI:

- AI Polish for your dictations.
- [Transcribe a File](/help/transcribe-a-file/), when you pick OpenAI as the polisher.
- [EnviousMeet](/help/enviousmeet-record-a-meeting/) summaries, when you pick OpenAI as the summary engine.

The choice between **ChatGPT plan** and **API key** is shared. If you change it in one place, it changes in all three.

Gemini and Claude do not have a plan sign-in in EnviousWispr. They still need your own API key.

### What does it cost?

EnviousWispr does not charge you anything. Polish counts toward your ChatGPT usage, and your plan's limits apply. To see how much you have used, click **Manage usage** on the OpenAI card. It opens the usage page on chatgpt.com.

### Should I use my plan or an API key?

| | ChatGPT plan | API key |
|---|---|---|
| What you need | ChatGPT Plus or Pro | An OpenAI API key |
| How you pay | Part of your plan, up to its limits | You pay OpenAI for what you use |
| Models | The models your plan offers here | The models your key can use that work for polish |
| **Faster polish** switch | Not available | Available with some models |

### What happens when I reach my plan limit?

You keep your words. The card shows **Plan limit reached**, and EnviousWispr stops sending text to your plan.

- **Dictations** are delivered without AI polish, the same way as usual. Filler-word removal and custom-word corrections still run if you have them on.
- **Files** are transcribed without AI polish.
- **Meeting summaries** are not written.

EnviousWispr does not start using the plan again on its own. When your plan has usage again, go to **AI Polish**, turn on **Enable AI Polish** if it is off, click **Change** if needed, and choose **OpenAI** and **ChatGPT plan**. If **Try plan again** is shown, click it.

To keep polishing dictations in the meantime, click **Use on-device polish**, which switches dictation to a model that runs on your Mac. For files and meeting summaries, choose a provider other than OpenAI on their own screens, or switch OpenAI to **API key** and use a saved key.

### Why does it say my account can't use its plan here?

OpenAI decides which accounts can use their plan in other apps, and it did not allow this one. Click **Use another account** to sign in with a different account, or choose **API key** or another provider.

If the card says **Plan use is off for this account.**, you signed in but did not allow EnviousWispr to use the plan. Click **Turn on plan use** and allow it in your browser.

### What is sent to OpenAI?

For a dictation, OpenAI gets your transcribed text and the cleanup instructions. The instructions can include the name of the app you are dictating into, your custom words and the language you chose. Your audio stays on your Mac. The text goes straight from your Mac to OpenAI, never through Envious Labs, and EnviousWispr asks OpenAI not to store it. [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/) covers files and meeting summaries too.

### How do I switch to a different ChatGPT account?

1. **Sign out.** Open **AI Polish**, turn on **Enable AI Polish** if needed, click **Change** and select **OpenAI** if needed, choose **ChatGPT plan**, then click **Sign out**.
2. **Click Use another account.** The button is next to **Continue with ChatGPT**, or below it in a narrow window.
3. **Sign in with the other account.** Your browser opens OpenAI's sign-in page. If it offers the old account, choose the other one there.

### How do I sign out?

Open **AI Polish**, turn on **Enable AI Polish** if needed, click **Change** and select **OpenAI** if needed, choose **ChatGPT plan**, then click **Sign out**. EnviousWispr deletes the saved sign-in from your Mac and asks OpenAI to end it. If OpenAI does not confirm, the card lets you know and offers **Open ChatGPT settings**, where you can disconnect EnviousWispr yourself.

Your sign-in is kept in the macOS Keychain, the same place the system keeps your other passwords. After you sign out, the Keychain still keeps a record of the account you used, with its email address when OpenAI provided it, so **Continue with ChatGPT** can offer the same account again.
