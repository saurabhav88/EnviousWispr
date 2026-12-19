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

Software engineering includes far more prose than most developers plan for. Between pull request descriptions, inline review comments, bug tickets, incident timelines, and architecture notes, you spend real time writing English between coding sessions.

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs running macOS 14 Sonoma or later, with a separate free Android app. Hold a keybind, talk through the explanation as you would to a teammate, and let go. Speech recognition runs on your Mac, optional cleanup tidies punctuation and filler words, and text lands wherever your cursor sits.

## PR descriptions without losing your train of thought

After debugging a tricky race condition, writing a thorough pull request summary often gets skipped for `"Fixed queue bug."` Reviewers then lose twenty minutes reverse-engineering your reasoning from the diff.

Instead, click into the PR description box, hold your keybind, and speak the context:

**Spoken:**
> "this PR adds configurable retry logic to the HTTP client um previously failed requests threw right away now it retries up to three times with exponential backoff and retry count plus multiplier go in the constructor I considered middleware first but direct integration is simpler without per-request policies"

**Pasted after local cleanup and polish:**
> Adds configurable retry logic to the HTTP client. Previously, failed requests threw right away. The client now retries up to three times with exponential backoff, with retry count and backoff multiplier passed in the constructor. Considered middleware first, then chose direct integration since per-request policies are not needed yet.

Speaking takes twenty seconds, keeps your focus on the code you wrote, and puts trade-offs upfront for reviewers.

## Review comments, tickets, and design docs

Dictation handles three other high-friction writing jobs around code:

- **Diff comments:** Keep your eyes on the diff in GitHub or your Git client instead of shifting into prose-typing mode. State what happens inside the loop, why it hurts, and the fix you recommend.
- **Tickets:** Speak reproduction steps, expected behavior, and actual behavior in order. With AI Polish on, spoken transitions and announced lists format cleanly without inventing extra steps.
- **Design docs:** Talk through how a subsystem routes traffic or handles retries as if onboarding a teammate, then refine the draft rather than facing an empty page.

## Technical terms: Custom Words and Self-Learning Dictionary

General speech models often stumble on crate names, internal packages, and project acronyms. Three tools under **Dictionary** fix that locally:

1. **Vocabulary Packs:** Turn on the **Tech** pack under **Dictionary** > **Vocabulary Packs** for common frameworks and programming terms.
2. **Your Words and Quick Add:** Add internal service names or teammate names in **Dictionary** > **Your Words**, or highlight a misheard spelling anywhere on your Mac and press **Control Shift W**.
3. **Self-Learning Dictionary:** When you correct a misheard term in a pasted PR comment, ticket, native app, or supported terminal such as Ghostty, EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) judges the edit on your Mac and learns both the spelling and mishearing with zero network traffic. In VS Code, Cursor, Windsurf, and Antigravity IDE, enable **Screen Reader Optimized** (`Toggle Screen Reader Accessibility Mode`) so editor tabs share pasted text with macOS accessibility.

## Version numbers, ports, and slash commands

Before any AI polish runs, deterministic rules on your Mac format common technical tokens automatically:

- `"version two point five point zero"` becomes `version 2.5.0`
- `"localhost colon three thousand"` becomes `localhost:3000`
- `"one nine two dot one six eight dot one dot one"` becomes `192.168.1.1`
- `"twenty twenty six dash nine dash twenty six"` becomes `2026-09-26`
- `"slash clear"` becomes `/clear`, even with **Spoken punctuation** off

See [How to Dictate Version Numbers, Ports and Slash Commands](/blog/dictate-version-numbers-ports-slash-commands-mac/) for all supported patterns.

## Reusable templates with Snippets

Under **Snippets**, save recurring review checklists, ticket templates, or staging URLs behind `backslash` (default keyword) plus a trigger. Dynamic fill-ins (`{{date}}`, `{{time}}`, `{{clipboard}}`) insert today's date or a copied issue link straight into a spoken sentence, and AI Polish leaves snippets untouched word for word. See [Using Snippets](/help/using-snippets/).

## Dictating into Remote Desktops and VMs

When reviewing diffs or testing builds inside virtual machines or remote sessions, EnviousWispr handles handoff explicitly. In **Apple Screen Sharing**, enabling **Edit > Use Shared Clipboard** lets EnviousWispr send `Cmd+V` automatically. For UTM, Parallels, VMware Fusion, or Windows App, **Dictation Settings** > **Clipboard** > **Remote desktop paste** starts at **Off (copy only)** and puts text on your Mac clipboard; you can set it to **Ctrl+V (Windows / Linux)** or **Cmd+V (Mac)** once clipboard sharing (such as SPICE guest tools in Linux VMs) is active. **Paste Last Dictation** (`Control Command V`) also works there. Read [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/).

## Privacy for proprietary codebases

Audio always stays on your Mac across both speech engines (**Fast / Parakeet Ultra** and **All Languages / Whisper Large v3 Turbo via `transcribe.cpp`**). During dictation, recordings sit in an encrypted backup on your Mac, and deletion is requested once text is saved; finished transcripts stay in **History** on your Mac until removed.

Keep transcript text local with deterministic cleanup (AI Polish off), **EG-1** (three sizes), **Apple Intelligence** (macOS 26+ with Apple Intelligence enabled; older macOS falls back to deterministic cleanup), **S1-mini**, or a **downloaded Ollama model** (unlike Ollama hosted models, which run on Ollama's servers). Opt-in OpenAI, Gemini, or Claude polish under your own API key sends transcript text directly to that provider. Review [Privacy Overview](/help/privacy-overview/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download).
