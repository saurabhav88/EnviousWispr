---
title: "How to Dictate Code Reviews and PR Descriptions on Mac"
description: "Speak clearer PR descriptions, diff comments, tickets, and design docs on Mac using local formatting, custom dictionaries, snippets, and VM paste."
topic: writing-productivity
pubDate: 2026-03-12
updatedDate: 2026-12-25
tags: ["developers", "dictation", "productivity", "code-review"]
keywords:
  - "dictate code reviews mac"
  - "dictate pull request descriptions"
  - "developer voice dictation macos"
  - "offline developer dictation"
draft: false
author: "Saurabh Vaish"
---

Reading a 600-line diff takes 10 minutes; typing polite, specific feedback on it takes 25. Pull request summaries, inline review notes, bug tickets, and design docs all pile up between coding sessions, and by the fourth review of the afternoon it's tempting to leave a curt comment or punt the PR summary to one line.

With EnviousWispr on an Apple Silicon Mac, you get a free, open-source dictation app for macOS 14 or later: click into a PR box, hold your keybind, explain your change or review note the way you'd tell a teammate, and let go. Speech recognition runs on your Mac and drops the cleaned text right where your cursor sat.

## PR descriptions and diff comments without sounding terse

After untangling an idempotency-key race condition, nobody wants to type three paragraphs summarizing why. So the PR description shrinks to `"Fixed retry bug."` and reviewers spend twenty minutes reverse-engineering your reasoning from the diff.

Speaking takes twenty seconds instead. Click into an inline GitHub comment box or PR description, hold your keybind, and talk through the context:

> this change fixes an idempotency key race when two checkout retries land at the same millisecond um previously both workers checked the cache before either wrote the lock so I added an atomic insert and bumped the retry backoff to three attempts with jitter

After local cleanup and our own on-device **EG-1** polish (**EG-1** scored 96.8%, **EG-1 Mini** scored 95.6%, and **EG-1 Micro** scored 92.4% on our 1,462-case English cleanup test at [public cleanup benchmarks](/benchmarks/)):

> This change fixes an idempotency-key race when two checkout retries land at the same millisecond. Previously, both workers checked the cache before either wrote the lock, so I added an atomic insert and bumped the retry backoff to three attempts with jitter.

You save your mental energy for code, and the author gets constructive context instead of a blunt one-liner.

## Tickets, inline notes, and design docs

Dictation helps across the rest of the review cycle too:

- **Inline GitHub comments:** Keep your eyes on the diff instead of shifting into essay mode. Say what happens inside the loop ("Watch out, this early return skips releasing the lock on timeout"), why it fails, and what fix you'd try.
- **Bug tickets:** Speak reproduction steps, expected behavior, and actual behavior in order. **AI Polish** can turn spoken repro steps into a cleaner list; give it a quick skim before filing.
- **Design docs:** Talk through how a subsystem handles retries or queues as if onboarding a colleague, then refine a real draft instead of staring at a blank page.

If a paste misses or you're inside a recognized remote screen, your text stays on the Mac clipboard; otherwise **Restore clipboard after paste** normally puts your previous clipboard back ([Clipboard Preservation](/help/clipboard-preservation/)).

## Getting internal names and library terms right

General speech models often stumble on crate names, internal packages, and team acronyms. Three tools under **Dictionary** handle those locally on your Mac:

1. **Vocabulary Packs:** Turn on the **Tech** pack under **Dictionary > Vocabulary Packs** for common frameworks and developer terms.
2. **Your Words and Quick Add:** Add internal service names or teammate names in **Dictionary > Your Words**. You can also highlight a misheard word in a readable app and press **Control Shift W** to open the **Quick Add** confirmation panel.
3. **Self-Learning Dictionary:** Fix a misheard term in a supported field, and EnviousWispr's [Self-Learning Dictionary](/help/self-learning-dictionary/) can check the edit locally and save both the spelling and mishearing. This works in native apps, terminals like Ghostty, and VS Code, Cursor, Windsurf, or Antigravity IDE once you open the Command Palette (`Cmd+Shift+P`), run `Toggle Screen Reader Accessibility Mode`, and turn on **Screen Reader Optimized** mode.

Dictionary learning runs locally on your Mac and never sends your words or corrections off it. See [What Data Is Collected](/help/what-data-is-collected/) and [Privacy Overview](/help/privacy-overview/) for full diagnostic details.

## Version numbers, ports, and slash commands

Before any AI polish runs, built-in formatting rules on your Mac convert common technical patterns automatically:

| You say | You get |
|---|---|
| `"version two point five point zero"` | `version 2.5.0` |
| `"localhost colon three thousand"` | `localhost:3000` |
| `"one nine two dot one six eight dot one dot one"` | `192.168.1.1` |
| `"twenty twenty six dash nine dash twenty six"` | `2026-09-26` |
| `"slash clear"` | `/clear` (even with **Spoken punctuation** off) |

See [How to Dictate Version Numbers, Ports and Slash Commands](/blog/dictate-version-numbers-ports-slash-commands-mac/) for all supported patterns.

## Reusable checklists with Snippets

Under **Snippets**, store review checklists, ticket templates, or staging URLs behind `backslash` plus a trigger, like `backslash pr checklist`. Live fill-ins such as `{{date}}`, `{{time}}`, and `{{clipboard}}` expand when spoken to drop today's date or a copied issue URL into a review, while **AI Polish** leaves saved snippet text untouched word for word. See [Using Snippets](/help/using-snippets/).

## Dictating into Remote Desktops and VMs

When you test builds inside a VM or remote session, EnviousWispr won't guess which paste shortcut the other OS expects:

- **Apple Screen Sharing:** Turn on **Edit > Use Shared Clipboard** so EnviousWispr can send `Cmd+V` automatically.
- **UTM, Parallels, VMware Fusion, or Windows App:** Under **Dictation Settings > Clipboard > Remote desktop paste**, these start at **Off (copy only)** and copy text to your Mac clipboard. Switch to **Ctrl+V (Windows / Linux)** or **Cmd+V (Mac)** once clipboard sharing is active inside the VM (the app marks third-party remote paste as experimental).

Read [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/) for full setup notes.

## Privacy for unreleased codebases

Voice audio stays on your Mac across all four local speech models (**Parakeet Ultra**, **Cohere Large**, **Cohere Small**, and **Whisper**), and **History** playback clips (controlled by **Save new dictation audio** under **App Settings > Recordings**) stay local too. To keep transcript text on your Mac as well, turn **Enable AI Polish** off or choose an on-Mac model: our own **EG-1** models ([three sizes](/blog/meet-the-new-eg-1-three-sizes/): **EG-1** 96.8%, **EG-1 Mini** 95.6%, **EG-1 Micro** 92.4% at [public cleanup benchmarks](/benchmarks/), under the EG-1 Community Model License), **Apple Intelligence** (macOS 26+), **S1-mini**, or a downloaded **Ollama** model. Opting into hosted **Ollama** models or **OpenAI** (with an eligible ChatGPT Plus or Pro plan or API key), **Gemini**, or **Claude** sends transcript text straight from your Mac to that provider.

Review [Privacy Overview](/help/privacy-overview/) and [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download).
