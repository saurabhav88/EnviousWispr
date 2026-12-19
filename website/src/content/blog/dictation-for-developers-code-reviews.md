---
title: "How to Dictate Code Reviews and PR Descriptions on Mac"
description: "Speak clearer PR descriptions, diff comments, tickets, and design docs on Mac using local formatting, custom dictionaries, snippets, and VM paste."
topic: writing-productivity
pubDate: 2026-03-12
updatedDate: 2026-12-19
tags: ["developers", "dictation", "productivity", "code-review"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "dictate code reviews mac"
  - "dictate pull request descriptions"
  - "developer voice dictation macos"
  - "offline developer dictation"
---

Engineering teams write far more English than anyone expects when they start. Pull request summaries, inline review notes, bug tickets, incident timelines, and design docs all pile up between coding sessions.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/). Hold a keybind, explain your change the way you would to a teammate, and let go. Speech recognition runs on your Mac, and EnviousWispr delivers the cleaned text to the field where your cursor sat when recording started.

## PR descriptions without losing your train of thought

After untangling a tricky race condition, nobody wants to type three paragraphs summarizing why. So the PR description shrinks to `"Fixed queue bug."` Then reviewers spend twenty minutes reverse-engineering your reasoning from the diff.

Speaking takes twenty seconds instead. Click into the PR box, hold your keybind, and talk through the context:

**Spoken:**
> "this PR adds configurable retry logic to the HTTP client um previously failed requests threw right away now it retries up to three times with exponential backoff and retry count plus multiplier go in the constructor I considered middleware first but direct integration is simpler without per-request policies"

**Pasted after local cleanup and polish:**
> Adds configurable retry logic to the HTTP client. Previously, failed requests threw right away. The client now retries up to three times with exponential backoff, with retry count and backoff multiplier passed in the constructor. Considered middleware first, then chose direct integration since per-request policies are not needed yet.

You keep your mental energy for code, and reviewers get the trade-offs upfront.

## Review comments, tickets, and design docs

Dictation helps with three other writing bottlenecks around code:

- **Diff comments:** Keep your eyes on the code in GitHub or your Git client instead of shifting into prose mode. Explain what happens inside the loop, why it fails, and what fix you suggest.
- **Bug tickets:** Speak reproduction steps, expected behavior, and actual behavior in order. With AI Polish on, spoken lists format cleanly without inventing extra steps.
- **Design docs:** Talk through how a subsystem handles retries or queues as if onboarding a colleague, then refine a real draft instead of staring at a blank page.

For a successful clipboard paste into a local app with Accessibility permission granted, **Restore clipboard after paste** normally puts your previous clipboard back. EnviousWispr leaves the dictation on your Mac clipboard after pasting into a recognized remote screen. If a window closed or an app refuses paste, EnviousWispr leaves your text on the clipboard and notifies you. A few apps do not expose cursor state to confirm missed pastes.

## Technical terms: Dictionary and Quick Add

General speech models often stumble on crate names, internal packages, and team acronyms. Three tools under **Dictionary** handle those locally on your Mac:

1. **Vocabulary Packs:** Turn on the **Tech** pack under **Dictionary** > **Vocabulary Packs** for common frameworks and developer terms.
2. **Your Words and Quick Add:** Add internal service names or teammate names in **Dictionary** > **Your Words**. You can also highlight a misheard word in a readable app and press **Control Shift W** to open the **Quick Add** confirmation panel.
3. **Self-Learning Dictionary:** Fix a misheard term in a supported field, and EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) **can** check the edit locally and save both the spelling and mishearing. This works in native apps, supported terminals like Ghostty, and VS Code, Cursor, Windsurf, or Antigravity IDE once **Screen Reader Optimized** mode is turned on.

No dictated words leave your Mac for dictionary learning. Optional dictionary diagnostics under **App Settings** > **Privacy** contain no correction text.

## Version numbers, ports, and slash commands

Before any AI polish runs, local rules on your Mac format common technical patterns automatically:

| You say | You get |
|---|---|
| `"version two point five point zero"` | `version 2.5.0` |
| `"localhost colon three thousand"` | `localhost:3000` |
| `"one nine two dot one six eight dot one dot one"` | `192.168.1.1` |
| `"twenty twenty six dash nine dash twenty six"` | `2026-09-26` |
| `"slash clear"` | `/clear` (even with **Spoken punctuation** off) |

See [How to Dictate Version Numbers, Ports and Slash Commands](/blog/dictate-version-numbers-ports-slash-commands-mac/) for all supported patterns.

## Reusable templates with Snippets

Under **Snippets**, store review checklists, ticket templates, or staging URLs behind `backslash` plus a trigger. Live fill-ins like `{{date}}`, `{{time}}`, and `{{clipboard}}` drop today's date or a copied issue link into a spoken sentence, and AI Polish leaves snippets untouched word for word. See [Using Snippets](/help/using-snippets/).

## Dictating into Remote Desktops and VMs

When testing builds inside virtual machines or remote sessions, EnviousWispr keeps handoff explicit:

- **Apple Screen Sharing:** Turn on **Edit > Use Shared Clipboard** so EnviousWispr can send `Cmd+V` automatically.
- **UTM, Parallels, VMware Fusion, or Windows App:** Under **Dictation Settings** > **Clipboard** > **Remote desktop paste**, these start at **Off (copy only)** and copy text to your Mac clipboard. Switch to **Ctrl+V (Windows / Linux)** or **Cmd+V (Mac)** once clipboard sharing is active inside the VM.

Read [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/) for full steps.

## Privacy for unreleased codebases

Voice audio stays on your Mac across both speech engines: **Fast** via Parakeet Ultra, and **All Languages** via Whisper Large v3 Turbo. During dictation, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. Separately, **Save dictation recordings** stays on by default so playback clips stay in **History** until you delete them or change **App Settings** > **Recordings**.

To keep transcript text on your Mac too, turn **Enable AI Polish** off or choose an on-Mac model:

- **EG-1:** Our own free model in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+.
- **Apple Intelligence:** Built-in on macOS 26+ when Apple Intelligence is turned on in System Settings; earlier macOS skips to local basic cleanup.
- **S1-mini:** Free ~484 MB download for macOS 14+.
- **Downloaded Ollama models:** Local models pulled directly to your Mac.

Hosted Ollama models (listed separately, requiring Ollama sign-in) and opt-in OpenAI, Gemini, or Claude keys send transcript text straight from your Mac to that provider.

Review [Privacy Overview](/help/privacy-overview/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download).
