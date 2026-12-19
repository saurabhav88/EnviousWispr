---
title: "Dictating Git Commits on macOS: Better Messages, Less Typing"
description: "Why typed commit messages collapse to one-liners, and how speaking the body captures the context your future teammates need."
topic: writing-productivity
pubDate: 2026-03-16
updatedDate: 2026-12-19
tags: ["developer", "git", "workflow", "dictation"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "dictate git commit messages"
  - "voice dictation terminal mac"
  - "better git commit messages"
  - "developer dictation macos"
---

Open `git log` on any busy repository six months in and you know what you will find: `"fix bug"`, `"update config"`, `"cleanup"`. Those one-liners rarely mean the developer did sloppy work. They happen because shifting from debugging code to typing two explanatory paragraphs at a terminal prompt feels tedious.

EnviousWispr is a free, open-source dictation app for Apple Silicon Macs. It runs on M1 or newer Macs with macOS 14 Sonoma or later under GPLv3, alongside a separate free [Android app](/android/). Click into your terminal or commit box, hold a keybind, explain why you made the change, and release. Speech recognition runs on your Mac, and EnviousWispr delivers the cleaned text to the field where your cursor sat when recording started.

## Why speaking captures the why better than typing

Typing nudges your brain toward brevity before your fingers even start moving. A thoughtful architectural trade-off shrinks down to `"refactor auth"`.

Speaking nudges you toward explanation. When a teammate asks why you changed a module, you answer naturally: what broke, why the old path failed, and why you picked the new trade-off. Dictating commit messages captures that explanation while the diff is fresh in your head.

## Type the subject, dictate the body

You do not need to speak conventional commit prefixes aloud. Split the commit cleanly:

1. **Type the header:** Type `git commit` or enter your subject line, such as `feat(auth): add rate limiting to login endpoint`. Typing the short prefix keeps formatting exact.
2. **Dictate the body:** Press Return for a blank line, hold your EnviousWispr keybind, and explain the reason for the change out loud.

**Spoken:**
> "so we were getting hammered by credential stuffing bots um so I added a sliding window counter in Redis with a default of five attempts per minute per IP"

**Pasted:**
> Credential stuffing bots were hammering the login endpoint. Added a sliding window counter in Redis with a default of five attempts per minute per IP.

## Before and after: terse typed commits vs spoken context

Typing the header and speaking the body takes roughly the same time as staring at a commit prompt, while leaving real context for whoever reads the blame later:

**Typed:** `fix tests`
**Header typed + body dictated:**
```
fix(api): correct assertion in user endpoint integration tests

The test compared against a stale fixture that omitted the
email_verified field added in v2.3. Updated the fixture and added an
explicit assertion for the field.
```

**Typed:** `update readme`
**Header typed + body dictated:**
```
docs: rewrite local setup steps for clarity

The previous instructions assumed Homebrew and skipped manual installation.
Documented both paths along with required environment variables.
```

**Typed:** `refactor`
**Header typed + body dictated:**
```
refactor(db): extract connection pooling into dedicated module

Connection pool setup was duplicated across three service files.
Moved configuration to a shared module with explicit pool size and
idle timeout settings. Existing tests pass with no behavior change.
```

## Making terminal dictation accurate

Three tools keep commit messages clean in Terminal, Ghostty, iTerm2, or editor commit panels:

- **Dictionary & Quick Add:** Turn on the **Tech** pack in **Dictionary** > **Vocabulary Packs** and add repo symbols in **Your Words**. Highlighting a readable word and pressing **Control Shift W** opens the **Quick Add** confirmation panel.
- **Self-Learning Dictionary:** Fix a spelling in Ghostty, a supported terminal, or a native commit box, and the local [Self-Learning Dictionary](/help/self-learning-dictionary/) can learn both the spelling and mishearing. In VS Code, Cursor, Windsurf, or Antigravity IDE, turn on **Screen Reader Optimized** mode first. No dictated words leave your Mac for dictionary learning, and optional dictionary diagnostics under **App Settings** > **Privacy** contain no correction text.
- **Technical formatting:** Deterministic rules format spoken version numbers (`version 2.5.0`), ports (`localhost:3000`), and dashed dates (`2026-09-26`) before AI polish runs. See [How to Dictate Version Numbers, Ports and Slash Commands](/blog/dictate-version-numbers-ports-slash-commands-mac/).
- **Clipboard and remote sessions:** For a successful clipboard paste into a local app, **Restore clipboard after paste** normally puts your previous clipboard back. EnviousWispr leaves the dictation on your Mac clipboard after pasting into a recognized remote screen. If a window refuses paste, EnviousWispr leaves your text on the clipboard and notifies you, though some apps do not verify missed pastes. For VMs or remote desktops, see [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/).

## Privacy for unreleased work

Commit bodies often describe internal architecture long before code ships. Both speech engines (**Fast** via Parakeet Ultra and **All Languages** via Whisper Large v3 Turbo) run on your Mac, so voice audio never leaves your machine.

During dictation, EnviousWispr keeps an encrypted backup on your Mac and requests its deletion once text saves. Separately, **Save dictation recordings** stays on by default so playback clips stay in **History** until you delete them or change **App Settings** > **Recordings**.

To keep transcript text local too, turn **Enable AI Polish** off or pick an on-Mac model:

- **EG-1:** Our own free model in [three sizes](/blog/meet-the-new-eg-1-three-sizes/) for macOS 14+.
- **Apple Intelligence:** Built-in on macOS 26+ when Apple Intelligence is turned on in System Settings; earlier macOS skips to local basic cleanup.
- **S1-mini:** Free ~484 MB download for macOS 14+.
- **Downloaded Ollama models:** Local models pulled directly to your Mac.

Hosted Ollama models (listed separately, requiring Ollama sign-in) and opt-in OpenAI, Gemini, or Claude keys send transcript text straight from your Mac to that provider.

To bring the same habit to pull requests, read [How to Dictate Code Reviews and PR Descriptions on Mac](/blog/dictation-for-developers-code-reviews/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download).
