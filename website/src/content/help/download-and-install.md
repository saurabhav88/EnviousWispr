---
title: "Download and Install"
description: "How to get EnviousWispr onto your Mac and open it the first time."
category: "getting-started"
section: "Basics"
order: 3
keywords: ["install", "download", "setup", "get started", "dmg", "first time", "where do i get it", "installation", "macOS warning", "cannot be opened", "security warning", "dock icon"]
related: ["system-requirements", "granting-permissions-microphone-accessibility-and-automation", "your-first-dictation"]
seeAlso: "getting-started-enviouswispr-under-2-minutes"
updated: 2026-12-27
deflection: "can_resolve"
---
EnviousWispr is a free, open-source dictation app for macOS. To install it, download the disk image from [enviouswispr.com](https://enviouswispr.com), drag EnviousWispr into your Applications folder, and open it. It takes about two minutes. There is no account to create and no subscription to start.

### Install EnviousWispr

1. **Download the disk image.** Go to [enviouswispr.com](https://enviouswispr.com) and download the installer file, which ends in `.dmg`.
2. **Open the file.** Double-click the downloaded file. A window appears showing the EnviousWispr icon next to the Applications folder.
3. **Move the app.** Drag the EnviousWispr icon onto the Applications folder icon beside it.
4. **Open the app.** Open your Applications folder and double-click EnviousWispr.

Open the app from Applications. Running it from a read-only disk image or a temporary location created by macOS can prevent updates.

### macOS warns me when I first open it

macOS may show a security warning because you downloaded the app from the internet. Click **Open** to go on.

### What setup asks you to do

The first time you open EnviousWispr, Setup starts on the **Welcome** screen. Click **Set up dictation**, and EnviousWispr walks you through setup in this order:

1. **Language.** On **Which language will you dictate in?**, choose your spoken language or keep **Detect automatically**.
2. **Speech model.** Setup recommends a speech model for your language and Mac, or click **Compare speech models** to pick **Parakeet Ultra**, **Cohere Large**, **Cohere Small**, or **Whisper**.
3. **AI polish.** Setup introduces AI polish and recommends an on-device model (such as **EG-1**, **EG-1 Mini**, or **EG-1 Micro**), or click **See all** to pick another on-device option (**Apple Intelligence** on macOS 26 or later, or **S1-mini**), open the **Cloud** tab for a cloud provider (**OpenAI**, **Gemini**, or **Claude**), or click **Skip AI polish**. To use Ollama, finish Setup, then open **AI Polish**.
4. **Downloads.** EnviousWispr starts downloading your speech model and any on-device AI polish model you chose. Click **Continue setup**; downloads keep running while you finish the remaining steps.
5. **Permissions.** Grant **Microphone** and **Accessibility** access so EnviousWispr can hear your voice, recognize a single modifier key, and paste text. With AI polish on, Accessibility access also lets EnviousWispr lay out emails and spell names as your screen shows them. You can turn that off with **Use what’s on screen** under **Dictation Settings** > **Clipboard**. See [Granting Permissions](/help/granting-permissions-microphone-accessibility-and-automation/).
6. **Choose your dictation key.** Keep the default **Right Option** key or click the key card to press a different key or shortcut. Click **Try your first dictation** to go on.
7. **Wait if needed.** If **Almost ready** appears, wait until **Try your first dictation** is available, then click it.
8. **Try your first dictation.** Dictate the sample sentence in the practice box, or click **Skip practice** to test dictation in another app later.
9. **Quick tips film.** Setup finishes with a short animated walkthrough using the speech model, AI polish, and key you chose. Watch it or skip ahead to open the app.

### Setup says the download is taking longer than expected

Before the practice box, the **Almost ready** screen waits for your AI polish model to download. If you are still waiting there for the AI polish download after your speech model and permissions are ready, the screen can show **This download is taking longer than expected.** with two buttons:

- **Skip ahead** takes you to the practice box now. AI polish keeps downloading while EnviousWispr is open and turns on by itself when it is done.
- **Keep waiting** stays on the screen until the download finishes. While the download is still running, a **Rather not wait? Skip ahead** link lets you skip ahead later.

You will not see this choice when the download is fast, or when you use Apple Intelligence, a cloud model, or no AI polish.

### Find EnviousWispr after installing

The EnviousWispr icon sits at the top right of your screen in the menu bar, near your system icons. Click it to open settings and history. EnviousWispr also shows in your Dock and in the Command-Tab app switcher like any Mac app, and choosing it there brings its window to the front.

### Keep EnviousWispr in the menu bar only

To hide the Dock icon when no EnviousWispr window is open, turn off **Show app in Dock** under **App Settings** > **Appearance**.

### Updates

EnviousWispr checks for updates automatically and tells you when a new version is ready to install. You never need to download the installer file again by hand. See [Auto-Updates](/help/auto-updates/).
